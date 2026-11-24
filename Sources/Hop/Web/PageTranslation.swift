import Foundation
import NaturalLanguage
import Translation
import WebKit

/// Tracks which DOM text-node segment each run of a translated AttributedString belongs to.
enum HopSegmentAttribute: AttributedStringKey {
    typealias Value = Int
    static let name = "HopTranslationSegment"
}

extension AttributeScopes {
    struct HopTranslationAttributes: AttributeScope {
        let hopSegment: HopSegmentAttribute
    }

    var hopTranslation: HopTranslationAttributes.Type { HopTranslationAttributes.self }
}

extension AttributeDynamicLookup {
    subscript<T: AttributedStringKey>(dynamicMember keyPath: KeyPath<AttributeScopes.HopTranslationAttributes, T>) -> T {
        self[T.self]
    }
}

/// Translates a batch of block-level sentences into per-segment strings matching each block's segments.
protocol PageTranslator {
    func translateTitle(_ title: String) async throws -> String
    func translate(_ blocks: [PageTranslation.Block]) async throws -> [[String]]
}

/// Translate Page, with macOS's own translation, as in Safari: on this Mac,
/// nothing sent anywhere.
///
/// The page's language is told from its text. Text nodes inside each block
/// container (paragraphs, headings, list items) are grouped into whole
/// sentences across inline links and styling (macOS 26.4+ attributed-string
/// translation) so word context is preserved while DOM elements, attributes,
/// links and event listeners stay untouched. Inline code and `translate="no"`
/// spans provide sentence context while coming back verbatim. Show Original
/// puts back what was there without clobbering text the page changed since.
///
/// The scripts run in Hop's own world: the page never sees them.
enum PageTranslation {
    /// A tab's translation: from, to, and whether the initial pass has gone through.
    struct State: Equatable {
        var from: Locale.Language
        var to: Locale.Language
        var finished = false
        /// Which run: a page translated, shown original and translated again is a new one.
        var id = UUID()
    }

    /// One DOM text node inside a block.
    struct Segment: Equatable {
        var text: String
        var skip: Bool = false
        /// True when HTML whitespace separates this segment from the previous one in the block.
        var spaceBefore: Bool = false
    }

    /// A group of adjacent inline segments forming one sentence or block to translate together.
    struct Block: Equatable {
        var id: Int
        var segmentOffset: Int = 0
        var segments: [Segment]
    }

    /// Limits for splitting oversized blocks at segment boundaries.
    static let maxBlockChars = 2000
    static let maxBlockSegments = 40
    /// Target blocks/segments per batch so translations stream onto the page promptly.
    static let batchBlocks = 25
    static let batchSegments = 60

    /// Shared client-world helper definitions for collecting blocks from a subtree.
    static let sharedJS = """
        var HARD_SKIP = /^(SCRIPT|STYLE|NOSCRIPT|TEXTAREA|PRE|TEMPLATE|IFRAME|OBJECT|CANVAS|SVG|MATH|SELECT|OPTION)$/i;
        var INLINE_SKIP = /^(CODE|KBD|SAMP|VAR)$/i;
        var INLINE_TAGS = /^(A|ABBR|B|BDI|BDO|CITE|CODE|DATA|DEL|DFN|EM|FONT|I|INS|KBD|LABEL|MARK|Q|S|SAMP|SMALL|SPAN|STRONG|SUB|SUP|TIME|U|VAR)$/i;
        function isSkipZone(e) {
          return INLINE_SKIP.test(e.tagName)
            || e.getAttribute('translate') === 'no'
            || (e.classList && e.classList.contains('notranslate'))
            || e.isContentEditable;
        }
        function isHardSkip(e) {
          return HARD_SKIP.test(e.tagName);
        }
        function isInline(e) {
          if (!INLINE_TAGS.test(e.tagName)) return false;
          var d = getComputedStyle(e).display;
          return d === 'inline' || d === 'contents';
        }
        function nearestBlock(el) {
          for (var e = el; e && e !== document.documentElement; e = e.parentElement) {
            if (!isInline(e)) return e;
          }
          return document.body || document.documentElement;
        }
        function inHardOrBlockSkip(el) {
          for (var e = el; e && e !== document.documentElement; e = e.parentElement) {
            if (isHardSkip(e)) return true;
            if (!isInline(e) && isSkipZone(e)) return true;
          }
          return false;
        }
        function collectFrom(roots, state, useOriginals) {
          var collected = [];
          function emit(container, buf) {
            if (!buf.length) return;
            var hasTranslatable = false;
            for (var i = 0; i < buf.length; i++) {
              if (!buf[i].skip) { hasTranslatable = true; break; }
            }
            if (!hasTranslatable) return;
            var id = state.nextBlockId++;
            var nodes = [], segments = [];
            for (var j = 0; j < buf.length; j++) {
              var s = buf[j];
              nodes.push(new WeakRef(s.node));
              if (!state.originals.has(s.node)) state.originals.set(s.node, s.raw);
              segments.push({ text: s.text, skip: s.skip, spaceBefore: s.spaceBefore });
            }
            state.blocks.set(id, { el: new WeakRef(container), nodes: nodes });
            collected.push({ id: id, el: container, segments: segments });
          }
          function walkContainer(container) {
            if (!container || !container.isConnected || isHardSkip(container)) return;
            if (!isInline(container) && isSkipZone(container)) return;
            var buf = [];
            var hadSpace = false;
            function flush() {
              if (buf.length) { emit(container, buf); buf = []; }
              hadSpace = false;
            }
            function visit(node, inSkip) {
              if (node.nodeType === 3) {
                var val = useOriginals && state.originals.has(node) ? state.originals.get(node) : node.nodeValue;
                if (!val) return;
                if (!/\\S/.test(val)) {
                  if (buf.length) hadSpace = true;
                  return;
                }
                var lead = val.match(/^\\s*/)[0];
                var trail = val.match(/\\s*$/)[0];
                var trimmed = val.slice(lead.length, val.length - trail.length);
                var spaceBefore = buf.length > 0 && (hadSpace || lead.length > 0 || buf[buf.length - 1].trail.length > 0);
                buf.push({ node: node, raw: val, text: trimmed, lead: lead, trail: trail, skip: inSkip, spaceBefore: spaceBefore });
                hadSpace = false;
                return;
              }
              if (node.nodeType !== 1) return;
              if (isHardSkip(node)) { flush(); return; }
              if (node.tagName === 'BR' || node.tagName === 'HR') { flush(); return; }
              var inline = isInline(node);
              var skipHere = inSkip || isSkipZone(node);
              if (!inline) {
                flush();
                if (!skipHere) walkContainer(node);
                return;
              }
              for (var c = node.firstChild; c; c = c.nextSibling) visit(c, skipHere);
            }
            for (var c = container.firstChild; c; c = c.nextSibling) visit(c, isSkipZone(container));
            flush();
          }
          for (var r = 0; r < roots.length; r++) walkContainer(roots[r]);
          var vh = window.innerHeight || 800;
          var rects = new Map();
          function bucket(el) {
            var r = rects.get(el);
            if (!r) { r = el.getBoundingClientRect(); rects.set(el, r); }
            if (r.bottom >= 0 && r.top <= vh) return 0;
            if (r.top > vh) return 1;
            return 2;
          }
          collected.sort(function (a, b) { return bucket(a.el) - bucket(b.el); });
          return collected.map(function (b) { return { id: b.id, segments: b.segments }; });
        }
        function restoreState(state) {
          if (!state) return false;
          if (state.observer) {
            try { state.observer.disconnect(); } catch (e) {}
            state.observer = null;
          }
          if (state.debounceTimer) { clearTimeout(state.debounceTimer); state.debounceTimer = null; }
          if (state.maxTimer) { clearTimeout(state.maxTimer); state.maxTimer = null; }
          state.blocks.forEach(function (block) {
            for (var i = 0; i < block.nodes.length; i++) {
              var n = block.nodes[i].deref();
              if (!n) continue;
              if (state.applied.has(n) && n.nodeValue === state.applied.get(n)) {
                var orig = state.originals.get(n);
                if (typeof orig === 'string') n.nodeValue = orig;
                state.applied.delete(n);
              }
            }
          });
          if (state.title !== null && (state.appliedTitle === null || document.title === state.appliedTitle)) {
            document.title = state.title;
          }
          return true;
        }
        """

    /// Collects the page's translatable text grouped into block-level sentences,
    /// viewport-first. Any prior translation is restored first so originals always go.
    static let collect = sharedJS + """
        if (window.hopTranslation) {
          restoreState(window.hopTranslation);
          window.hopTranslation = null;
        }
        var state = {
          run: run,
          nextBlockId: 1,
          blocks: new Map(),
          originals: new WeakMap(),
          applied: new WeakMap(),
          title: document.title,
          appliedTitle: null,
          observer: null,
          debounceTimer: null,
          maxTimer: null
        };
        var root = document.body || document.documentElement;
        var blocks = root ? collectFrom([root], state, false) : [];
        window.hopTranslation = state;
        return { title: document.title, blocks: blocks };
        """

    /// Puts translated block segments in place, preserving each text node's
    /// original leading/trailing whitespace and leaving elements, attributes,
    /// hrefs and event listeners untouched.
    static let apply = """
        var state = window.hopTranslation;
        if (!state || state.run !== run) return false;
        if (Array.isArray(updates)) {
          for (var u = 0; u < updates.length; u++) {
            var item = updates[u];
            var block = state.blocks.get(item.id);
            if (!block) continue;
            var offset = item.offset || 0;
            var texts = item.texts || [];
            for (var k = 0; k < texts.length; k++) {
              var text = texts[k];
              if (typeof text !== 'string') continue;
              var ref = block.nodes[offset + k];
              var node = ref && ref.deref();
              if (!node || !node.isConnected) continue;
              var original = state.originals.get(node);
              if (typeof original !== 'string') continue;
              // If the page modified this node while translation was in flight, keep the page's text.
              var prevApplied = state.applied.get(node);
              if (node.nodeValue !== original && node.nodeValue !== prevApplied) continue;
              var nextValue = original.match(/^\\s*/)[0] + text + original.match(/\\s*$/)[0];
              if (node.nodeValue !== nextValue) node.nodeValue = nextValue;
              state.applied.set(node, nextValue);
            }
          }
        }
        if (typeof title === 'string') {
          document.title = title;
          state.appliedTitle = title;
        }
        if (state.observer) {
          try { state.observer.takeRecords(); } catch (e) {}
        }
        return true;
        """

    static let restore = sharedJS + """
        var state = window.hopTranslation;
        if (!state) return false;
        restoreState(state);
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

    /// Parses raw JS block payloads into typed `Block` values.
    static func parseBlocks(_ raw: Any?) -> [Block] {
        guard let list = raw as? [[String: Any]] else { return [] }
        return list.compactMap { entry in
            guard let id = entry["id"] as? Int,
                  let rawSegments = entry["segments"] as? [[String: Any]], !rawSegments.isEmpty else { return nil }
            let segments = rawSegments.compactMap { seg -> Segment? in
                guard let text = seg["text"] as? String else { return nil }
                return Segment(text: text, skip: (seg["skip"] as? Bool) ?? false,
                               spaceBefore: (seg["spaceBefore"] as? Bool) ?? false)
            }
            guard !segments.isEmpty else { return nil }
            return Block(id: id, segmentOffset: 0, segments: segments)
        }
    }

    /// Splits blocks over `maxChars` characters or `maxSegments` segments at segment boundaries.
    /// Chunks that contain only skip segments are omitted.
    static func split(_ blocks: [Block], maxChars: Int = maxBlockChars, maxSegments: Int = maxBlockSegments) -> [Block] {
        var out: [Block] = []
        for block in blocks {
            var start = 0
            while start < block.segments.count {
                var end = start
                var chars = 0
                while end < block.segments.count {
                    let seg = block.segments[end]
                    let extra = (end > start && seg.spaceBefore ? 1 : 0) + seg.text.count
                    if end > start && (end - start >= maxSegments || chars + extra > maxChars) {
                        break
                    }
                    chars += extra
                    end += 1
                }
                var slice = Array(block.segments[start..<end])
                if !slice.isEmpty { slice[0].spaceBefore = false }
                if slice.contains(where: { !$0.skip }) {
                    out.append(Block(id: block.id, segmentOffset: block.segmentOffset + start, segments: slice))
                }
                start = end
            }
        }
        return out
    }

    /// Builds an AttributedString for a multi-segment block, tagging each segment
    /// with `HopSegmentAttribute` and marking skip segments with `skipsTranslation`.
    @available(macOS 26.4, *)
    static func attributedSource(for segments: [Segment]) -> AttributedString {
        var out = AttributedString()
        for (index, segment) in segments.enumerated() {
            if segment.spaceBefore {
                out.append(AttributedString(" "))
            }
            var piece = AttributedString(segment.text)
            piece[HopSegmentAttribute.self] = index
            if segment.skip {
                piece[AttributeScopes.TranslationAttributes.SkipTranslationAttribute.self] = true
            }
            out.append(piece)
        }
        return out
    }

    /// Distributes runs of a translated AttributedString back to the original DOM
    /// text-node segments.
    ///
    /// Returns `nil` when segments come back out of order (e.g. word reordering
    /// splits one node across another) or when a non-skip segment that originally
    /// had text comes back empty (a link would vanish), signaling the caller to
    /// fall back to per-segment translation for this block.
    static func distribute(_ target: AttributedString, originals: [Segment]) -> [String]? {
        guard !originals.isEmpty else { return [] }
        var buckets = Array(repeating: "", count: originals.count)
        var highestSegment = -1
        var lastSegment: Int?
        var lastNonSkipSegment: Int?
        var pendingSpace = ""
        var pendingUnattributed = ""

        for run in target.runs {
            let piece = String(target[run.range].characters)
            if let id = run[HopSegmentAttribute.self] {
                guard originals.indices.contains(id) else { return nil }
                if id < highestSegment { return nil }
                highestSegment = id
                if originals[id].skip {
                    pendingSpace = ""
                    lastSegment = id
                    continue
                }
                if !pendingUnattributed.isEmpty {
                    buckets[id].append(pendingUnattributed)
                    pendingUnattributed = ""
                }
                if id == lastSegment, !pendingSpace.isEmpty {
                    buckets[id].append(pendingSpace)
                }
                pendingSpace = ""
                buckets[id].append(piece)
                lastSegment = id
                lastNonSkipSegment = id
            } else if piece.allSatisfy(\.isWhitespace) {
                pendingSpace.append(piece)
            } else if let prev = lastSegment, !originals[prev].skip {
                if !pendingSpace.isEmpty {
                    buckets[prev].append(pendingSpace)
                    pendingSpace = ""
                }
                buckets[prev].append(piece)
            } else {
                if !pendingSpace.isEmpty, !pendingUnattributed.isEmpty {
                    pendingUnattributed.append(pendingSpace)
                }
                pendingSpace = ""
                pendingUnattributed.append(piece)
            }
        }

        if !pendingUnattributed.isEmpty {
            guard let targetIdx = lastNonSkipSegment else { return nil }
            buckets[targetIdx].append(pendingUnattributed)
        }

        var result = Array(repeating: "", count: originals.count)
        for i in originals.indices {
            if originals[i].skip {
                result[i] = originals[i].text
                continue
            }
            let trimmed = buckets[i].trimmingCharacters(in: .whitespacesAndNewlines)
            if !originals[i].text.isEmpty, trimmed.isEmpty { return nil }
            result[i] = trimmed
        }
        return result
    }

    /// Translates the page through `translator`, the title first, then batches
    /// of blocks viewport-first, applying each batch as it comes back.
    static func run(in webView: WKWebView, run: UUID, stillWanted: @escaping () -> Bool,
                    translator: any PageTranslator) async throws {
        guard let found = try await webView.callAsyncJavaScript(collect, arguments: ["run": run.uuidString],
                                                                contentWorld: .defaultClient) as? [String: Any] else {
            throw TranslationError.nothingToTranslate
        }
        let blocks = split(parseBlocks(found["blocks"]))
        let title = found["title"] as? String ?? ""
        guard !blocks.isEmpty || !title.isEmpty else { throw TranslationError.nothingToTranslate }
        if !title.isEmpty {
            let translatedTitle = try await translator.translateTitle(title)
            guard stillWanted() else { return }
            _ = try await webView.callAsyncJavaScript(apply,
                                                      arguments: ["run": run.uuidString, "updates": [[String: Any]](), "title": translatedTitle],
                                                      contentWorld: .defaultClient)
        }
        try await translateAndApply(blocks, in: webView, run: run, stillWanted: stillWanted, translator: translator)
    }

    /// Translates a list of blocks in streaming batches and applies each batch to `webView`.
    static func translateAndApply(_ blocks: [Block], in webView: WKWebView, run: UUID,
                                  stillWanted: @escaping () -> Bool,
                                  translator: any PageTranslator) async throws {
        var index = 0
        while index < blocks.count {
            guard stillWanted() else { return }
            var end = index
            var segCount = 0
            while end < blocks.count {
                let count = blocks[end].segments.count
                if end > index && (end - index >= batchBlocks || segCount + count > batchSegments) { break }
                segCount += count
                end += 1
            }
            let batch = Array(blocks[index..<end])
            let results = try await translator.translate(batch)
            guard stillWanted() else { return }
            var updates: [[String: Any]] = []
            updates.reserveCapacity(batch.count)
            for (block, translated) in zip(batch, results) {
                var texts: [Any] = []
                texts.reserveCapacity(block.segments.count)
                for (segIndex, segment) in block.segments.enumerated() {
                    if segment.skip || !translated.indices.contains(segIndex) {
                        texts.append(NSNull())
                    } else {
                        texts.append(translated[segIndex])
                    }
                }
                updates.append(["id": block.id, "offset": block.segmentOffset, "texts": texts])
            }
            _ = try await webView.callAsyncJavaScript(apply,
                                                      arguments: ["run": run.uuidString, "updates": updates, "title": NSNull()],
                                                      contentWorld: .defaultClient)
            index = end
        }
    }

    static func restore(_ webView: WKWebView) async {
        _ = try? await webView.callAsyncJavaScript(restore, contentWorld: .defaultClient)
    }

    /// A batch through macOS's translation, in order; a piece it couldn't do stays as it was.
    static func translate(_ texts: [String], with session: TranslationSession) async throws -> [String] {
        guard !texts.isEmpty else { return [] }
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

    /// Fits the outer start and end of a whole translated block to the original block's
    /// casing and punctuation without altering mid-sentence capitalization.
    static func fitBlock(_ pieces: [String], to originals: [Segment]) -> [String] {
        var out = pieces
        if let firstIdx = originals.firstIndex(where: { !$0.skip && !$0.text.isEmpty }),
           out.indices.contains(firstIdx),
           let origFirst = originals[firstIdx].text.first, origFirst.isLowercase,
           let transFirst = out[firstIdx].first, transFirst.isUppercase {
            out[firstIdx] = transFirst.lowercased() + out[firstIdx].dropFirst()
        }
        let stops: Set<Character> = [".", "。", "!", "?"]
        if let lastIdx = originals.lastIndex(where: { !$0.skip && !$0.text.isEmpty }),
           out.indices.contains(lastIdx),
           let transEnd = out[lastIdx].last, stops.contains(transEnd),
           let origEnd = originals[lastIdx].text.last, !stops.contains(origEnd), !origEnd.isPunctuation {
            out[lastIdx].removeLast()
        }
        return out
    }

    // MARK: - Translators

    /// Uses macOS's on-device TranslationSession: attributed-string whole-sentence
    /// translation for multi-segment blocks on macOS 26.4+ (with per-segment fallback
    /// on reordering or dropped spans), and fast batched plain translation for
    /// single-segment blocks and macOS < 26.4.
    struct SystemTranslator: PageTranslator {
        let session: TranslationSession

        func translateTitle(_ title: String) async throws -> String {
            try await PageTranslation.translate([title], with: session).first ?? title
        }

        func translate(_ blocks: [Block]) async throws -> [[String]] {
            var results = blocks.map { $0.segments.map(\.text) }

            // Collect single-segment blocks (and on < 26.4, every non-skip segment) into one batch.
            var batchSlots: [(block: Int, segment: Int, text: String)] = []
            var multiBlockIndices: [Int] = []

            for (bi, block) in blocks.enumerated() {
                if block.segments.count == 1 {
                    if !block.segments[0].skip {
                        batchSlots.append((bi, 0, block.segments[0].text))
                    }
                } else if #available(macOS 26.4, *) {
                    multiBlockIndices.append(bi)
                } else {
                    for (si, seg) in block.segments.enumerated() where !seg.skip {
                        batchSlots.append((bi, si, seg.text))
                    }
                }
            }

            if !batchSlots.isEmpty {
                let translated = try await PageTranslation.translate(batchSlots.map(\.text), with: session)
                for (slot, text) in zip(batchSlots, translated) {
                    results[slot.block][slot.segment] = text
                }
            }

            if #available(macOS 26.4, *) {
                var fallbackSlots: [(block: Int, segment: Int, text: String)] = []
                for bi in multiBlockIndices {
                    try Task.checkCancellation()
                    let segments = blocks[bi].segments
                    let source = PageTranslation.attributedSource(for: segments)
                    let response = try await session.translate(source)
                    if let target = response.attributedTargetText,
                       let distributed = PageTranslation.distribute(target, originals: segments) {
                        results[bi] = PageTranslation.fitBlock(distributed, to: segments)
                    } else {
                        for (si, seg) in segments.enumerated() where !seg.skip {
                            fallbackSlots.append((bi, si, seg.text))
                        }
                    }
                }
                if !fallbackSlots.isEmpty {
                    let translated = try await PageTranslation.translate(fallbackSlots.map(\.text), with: session)
                    for (slot, text) in zip(fallbackSlots, translated) {
                        results[slot.block][slot.segment] = text
                    }
                }
            }

            return results
        }
    }

    /// Stand-in translator for UI scripts and unit tests: builds a real attributed
    /// target uppercasing non-skip segments with `<LANG>:` at the start of each
    /// block, then runs it through `PageTranslation.distribute`.
    struct FakeTranslator: PageTranslator {
        let target: Locale.Language

        private var prefix: String {
            (target.languageCode?.identifier ?? "?").uppercased() + ":"
        }

        func translateTitle(_ title: String) async throws -> String {
            prefix + title.uppercased()
        }

        func translate(_ blocks: [Block]) async throws -> [[String]] {
            blocks.map { block in
                var attributed = AttributedString()
                var addedPrefix = false
                for (index, segment) in block.segments.enumerated() {
                    if segment.spaceBefore {
                        attributed.append(AttributedString(" "))
                    }
                    let text: String
                    if segment.skip {
                        text = segment.text
                    } else if !addedPrefix {
                        addedPrefix = true
                        text = prefix + segment.text.uppercased()
                    } else {
                        text = segment.text.uppercased()
                    }
                    var piece = AttributedString(text)
                    piece[HopSegmentAttribute.self] = index
                    attributed.append(piece)
                }
                return PageTranslation.distribute(attributed, originals: block.segments)
                    ?? block.segments.map { $0.skip ? $0.text : $0.text.uppercased() }
            }
        }
    }
}
