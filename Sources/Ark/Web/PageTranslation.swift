import Foundation
import NaturalLanguage
import Translation
import WebKit

/// Translate Page, with macOS's own translation, as in Safari: on this Mac,
/// nothing sent anywhere.
///
/// The page's language is told from its text. Its text is then translated a
/// piece at a time (each run of text between tags), from the top, and each
/// piece is put back where it was, so links, styling and layout stay as they
/// were. Code, form fields and anything marked `translate="no"` are left
/// alone. Show Original puts back what was there. A sentence split by a link
/// is translated in parts; text the page adds later stays as it came.
///
/// The scripts run in Ark's own world: the page never sees them.
enum PageTranslation {
    /// A tab's translation: from, to, and whether it has gone through.
    struct State: Equatable {
        var from: Locale.Language
        var to: Locale.Language
        var finished = false
        /// Which run: a page translated, shown original and translated again is a new one.
        var id = UUID()
    }

    /// Pieces sent to the translator at a time.
    static let batchSize = 60

    /// The page's text, a piece per text node, in order. A page already
    /// translated is put back first, so it's always the original that goes.
    static let collect = """
        var skip = /^(SCRIPT|STYLE|NOSCRIPT|TEXTAREA|CODE|PRE|KBD|SAMP|VAR|TEMPLATE|IFRAME|OBJECT|CANVAS|SVG|MATH|SELECT|OPTION)$/i;
        function skipped(e) {
          for (; e; e = e.parentElement) {
            if (skip.test(e.tagName) || e.getAttribute('translate') === 'no' || e.classList.contains('notranslate') || e.isContentEditable) return true;
          }
          return false;
        }
        var state = window.hopTranslation;
        if (state) {
          state.nodes.forEach(function (n, i) { n.nodeValue = state.originals[i]; });
          if (state.title !== null) document.title = state.title;
        }
        state = { nodes: [], originals: [], title: document.title };
        var walker = document.createTreeWalker(document.body || document.documentElement, NodeFilter.SHOW_TEXT, {
          acceptNode: function (n) {
            return /\\S/.test(n.nodeValue) && !skipped(n.parentElement) ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_REJECT;
          }
        });
        for (var n; (n = walker.nextNode());) { state.nodes.push(n); state.originals.push(n.nodeValue); }
        window.hopTranslation = state;
        return { title: document.title, texts: state.originals.map(function (t) { return t.trim(); }) };
        """

    /// Puts translated pieces in place, from `start`, keeping the spaces
    /// around each; and the title, if one is given.
    static let apply = """
        var state = window.hopTranslation;
        if (!state) return false;
        texts.forEach(function (text, k) {
          var node = state.nodes[start + k], original = state.originals[start + k];
          if (!node || typeof text !== 'string') return;
          node.nodeValue = original.match(/^\\s*/)[0] + text + original.match(/\\s*$/)[0];
        });
        if (typeof title === 'string') document.title = title;
        return true;
        """

    static let restore = """
        var state = window.hopTranslation;
        if (!state) return false;
        state.nodes.forEach(function (n, i) { n.nodeValue = state.originals[i]; });
        if (state.title !== null) document.title = state.title;
        window.hopTranslation = null;
        return true;
        """

    /// The page's language, told from its text, else from what it says it is.
    static func language(of webView: WKWebView) async -> Locale.Language? {
        let script = "return { text: document.body ? document.body.innerText.slice(0, 5000) : '', lang: document.documentElement.lang || '' }"
        guard let found = try? await webView.callAsyncJavaScript(script, contentWorld: .defaultClient) as? [String: Any] else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(found["text"] as? String ?? "")
        if let language = recognizer.dominantLanguage, language != .undetermined,
           (recognizer.languageHypotheses(withMaximum: 1)[language] ?? 0) > 0.5 {
            return Locale.Language(identifier: language.rawValue)
        }
        let said = found["lang"] as? String ?? ""
        return said.isEmpty ? nil : Locale.Language(identifier: said)
    }

    /// The language pages are translated into: yours, the first in System
    /// Settings › General › Language & Region.
    static var target: Locale.Language { Locale.Language(identifier: Locale.preferredLanguages.first ?? "en") }

    /// Yours, as macOS's translation offers it: English (Egypt) becomes
    /// English as written in the US or UK, whichever it has.
    static func translatableTarget() async -> Locale.Language {
        let preferred = target
        let supported = await LanguageAvailability().supportedLanguages
        if let exact = supported.first(where: { $0.maximalIdentifier == preferred.maximalIdentifier }) { return exact }
        let near = supported.filter { $0.languageCode == preferred.languageCode && $0.script == preferred.script }
        return near.first { $0.region == preferred.region } ?? near.first ?? preferred
    }

    static func name(of language: Locale.Language) -> String {
        language.languageCode.flatMap { Locale.current.localizedString(forLanguageCode: $0.identifier) } ?? language.minimalIdentifier
    }

    static func sameLanguage(_ a: Locale.Language, _ b: Locale.Language) -> Bool {
        a.languageCode == b.languageCode && (a.script == nil || b.script == nil || a.script == b.script)
    }

    /// Translates the page through `translate`, the title first, then a
    /// batch at a time from the top, each put in place as it comes back.
    /// Stops as soon as `stillWanted` says the page has moved on.
    static func run(in webView: WKWebView, stillWanted: @escaping () -> Bool,
                    translate: ([String]) async throws -> [String]) async throws {
        guard let found = try await webView.callAsyncJavaScript(collect, contentWorld: .defaultClient) as? [String: Any],
              let texts = found["texts"] as? [String], !texts.isEmpty else { throw TranslationError.nothingToTranslate }
        if let title = found["title"] as? String, !title.isEmpty, let translated = try await translate([title]).first, stillWanted() {
            _ = try await webView.callAsyncJavaScript(apply, arguments: ["start": 0, "texts": [String](), "title": translated],
                                                      contentWorld: .defaultClient)
        }
        var start = 0
        while start < texts.count {
            guard stillWanted() else { return }
            let batch = Array(texts[start..<min(start + batchSize, texts.count)])
            let translated = try await translate(batch)
            guard stillWanted() else { return }
            _ = try await webView.callAsyncJavaScript(apply, arguments: ["start": start, "texts": translated, "title": NSNull()],
                                                      contentWorld: .defaultClient)
            start += batch.count
        }
    }

    static func restore(_ webView: WKWebView) async {
        _ = try? await webView.callAsyncJavaScript(restore, contentWorld: .defaultClient)
    }

    /// A batch through macOS's translation, in order; a piece it couldn't do stays as it was.
    static func translate(_ texts: [String], with session: TranslationSession) async throws -> [String] {
        let requests = texts.enumerated().map { TranslationSession.Request(sourceText: $1, clientIdentifier: String($0)) }
        var out = texts
        for response in try await session.translations(from: requests) {
            if let index = response.clientIdentifier.flatMap(Int.init), out.indices.contains(index) {
                out[index] = fit(response.targetText, to: texts[index])
            }
        }
        return out
    }

    /// A piece comes back as if it were a sentence of its own: a link's
    /// words in mid-sentence capitalized, a heading given a full stop. It's
    /// made to start and end the way the original did.
    static func fit(_ translated: String, to original: String) -> String {
        var text = translated
        if let first = original.first, first.isLowercase, let start = text.first, start.isUppercase {
            text = start.lowercased() + text.dropFirst()
        }
        let stops: Set<Character> = [".", "。", "!", "?"]
        if let end = text.last, stops.contains(end), let last = original.last, !stops.contains(last), !last.isPunctuation {
            text.removeLast()
        }
        return text
    }
}
