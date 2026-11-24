import Foundation
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// Translate Page: block grouping, attributed distribution, fallbacks and DOM updates.
    @MainActor @Suite(.serialized) struct TranslationTests {
        private func makeAttributed(_ runs: [(String, Int?)]) -> AttributedString {
            var out = AttributedString()
            for (text, id) in runs {
                var piece = AttributedString(text)
                if let id { piece[HopSegmentAttribute.self] = id }
                out.append(piece)
            }
            return out
        }

        @Test func aPieceStartsAndEndsAsTheOriginalDid() {
            // A link's words in mid-sentence stay in lower case.
            #expect(PageTranslation.fit("A link", to: "un lien") == "a link")
            // A heading doesn't gain a full stop; a sentence keeps its own.
            #expect(PageTranslation.fit("Hello, everyone.", to: "Bonjour le monde") == "Hello, everyone")
            #expect(PageTranslation.fit("It rains.", to: "Il pleut.") == "It rains.")
            #expect(PageTranslation.fit("Really?", to: "Vraiment ?") == "Really?")
            // A name the translator capitalizes because the original did stays so.
            #expect(PageTranslation.fit("Paris", to: "Paris") == "Paris")
        }

        @Test func languagesCompareByLanguageNotRegion() {
            let english = Locale.Language(identifier: "en-US")
            #expect(PageTranslation.sameLanguage(english, Locale.Language(identifier: "en-EG")))
            #expect(!PageTranslation.sameLanguage(english, Locale.Language(identifier: "fr")))
            // Chinese written two ways is two languages to read.
            #expect(!PageTranslation.sameLanguage(Locale.Language(identifier: "zh-Hans"), Locale.Language(identifier: "zh-Hant")))
        }

        @Test func distributeMapsInOrderRunsAndDropsInterSegmentWhitespace() {
            let originals: [PageTranslation.Segment] = [
                .init(text: "Ceci est", skip: false, spaceBefore: false),
                .init(text: "un lien", skip: false, spaceBefore: true),
                .init(text: "ici.", skip: false, spaceBefore: true),
            ]
            // Whitespace between different segments is dropped; whitespace splitting runs of the same segment is kept.
            let target = makeAttributed([
                ("This", 0), (" ", nil), ("is", 0),
                (" ", nil),
                ("a link", 1),
                (" ", nil),
                ("here.", 2),
            ])
            #expect(PageTranslation.distribute(target, originals: originals) == ["This is", "a link", "here."])
        }

        @Test func distributeReturnsNilOnWordReorderingOrDroppedLink() {
            let originals: [PageTranslation.Segment] = [
                .init(text: "le", skip: false, spaceBefore: false),
                .init(text: "lien", skip: false, spaceBefore: true),
                .init(text: "rouge.", skip: false, spaceBefore: true),
            ]
            // Probe's word-reordering case: runs come back as [0, 2, 1, 2].
            let reordered = makeAttributed([
                ("the", 0), (" ", nil), ("red", 2), (" ", nil), ("link", 1), (".", 2),
            ])
            #expect(PageTranslation.distribute(reordered, originals: originals) == nil)

            // A non-skip link segment vanished completely -> fall back instead of dropping the link text.
            let dropped = makeAttributed([
                ("the", 0), (" ", nil), ("red.", 2),
            ])
            #expect(PageTranslation.distribute(dropped, originals: originals) == nil)
        }

        @Test func distributeKeepsSkipSegmentsVerbatimAndAttachesUnattributedText() {
            let originals: [PageTranslation.Segment] = [
                .init(text: "Exécutez", skip: false, spaceBefore: false),
                .init(text: "npm test", skip: true, spaceBefore: true),
                .init(text: "maintenant", skip: false, spaceBefore: true),
            ]
            let target = makeAttributed([
                ("¡", nil), ("Run", 0), (" ", nil), ("MUTATED", 1), (" ", nil), ("now", 2), ("!", nil),
            ])
            #expect(PageTranslation.distribute(target, originals: originals) == ["¡Run", "npm test", "now!"])
        }

        @Test func splitRespectsCharAndSegmentCapsWithoutDroppingOrLooping() {
            let manySegments = (0..<95).map { PageTranslation.Segment(text: "w\($0)", skip: false, spaceBefore: $0 > 0) }
            let blocks = [PageTranslation.Block(id: 1, segments: manySegments)]
            let chunks = PageTranslation.split(blocks, maxChars: 2000, maxSegments: 40)
            #expect(chunks.count == 3)
            #expect(chunks.map(\.segmentOffset) == [0, 40, 80])
            #expect(chunks.map { $0.segments.count } == [40, 40, 15])
            #expect(chunks.allSatisfy { $0.segments[0].spaceBefore == false })

            // Oversized single segment still makes progress without looping.
            let huge = PageTranslation.Block(id: 2, segments: [.init(text: String(repeating: "a", count: 3000))])
            let splitHuge = PageTranslation.split([huge], maxChars: 2000, maxSegments: 40)
            #expect(splitHuge.count == 1)
            #expect(splitHuge[0].segments[0].text.count == 3000)

            // All-skip block is dropped.
            let skipOnly = PageTranslation.Block(id: 3, segments: [.init(text: "code()", skip: true)])
            #expect(PageTranslation.split([skipOnly]).isEmpty)
        }

        @Test func fitBlockPreservesMidSentenceCasingAndFixesOuterEdges() {
            let originals: [PageTranslation.Segment] = [
                .init(text: "bonjour", skip: false, spaceBefore: false),
                .init(text: "Paris", skip: false, spaceBefore: true),
            ]
            #expect(PageTranslation.fitBlock(["Hello", "Paris."], to: originals) == ["hello", "Paris"])
        }

        private final class LoadWaiter: NSObject, WKNavigationDelegate {
            var continuation: CheckedContinuation<Void, Never>?
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
                continuation?.resume()
                continuation = nil
            }
        }

        private func loadHTML(_ html: String) async -> WKWebView {
            let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
            let waiter = LoadWaiter()
            webView.navigationDelegate = waiter
            await withCheckedContinuation { continuation in
                waiter.continuation = continuation
                webView.loadHTMLString(html, baseURL: URL(string: "https://example.test/"))
            }
            webView.navigationDelegate = nil
            return webView
        }

        @Test func wholeSentenceDOMTranslationPreservesLinksListenersCodeAndPageEdits() async throws {
            let html = """
                <!doctype html><html lang="fr"><head><title>Bonjour</title></head><body>
                <p id="p">Ceci est <a id="link" href="#suite">un lien</a> ici.</p>
                <p id="adj"><strong>Bonjour</strong> <em>le monde</em></p>
                <p id="mixed">Lancez <code id="inline-code">npm test</code> vite.</p>
                <p id="br">Un<br>Deux</p>
                <a id="blocklink" href="#card" style="display:block">Carte</a>
                <p id="keep" translate="no">Hop</p>
                <p id="edited">Avant</p>
                <script>
                document.getElementById('link').addEventListener('click', function () {
                  document.body.dataset.clicked = '1';
                });
                </script>
                </body></html>
                """
            let webView = await loadHTML(html)
            let run = UUID()
            let translator = PageTranslation.FakeTranslator(target: Locale.Language(identifier: "en"))
            try await PageTranslation.run(in: webView, run: run, stillWanted: { true }, translator: translator)

            func eval(_ expr: String) async throws -> String {
                let value = try await webView.callAsyncJavaScript("return String(\(expr))", contentWorld: .defaultClient)
                return value as? String ?? ""
            }

            // Title and inline link translated as one block (no EN: mid-sentence).
            #expect(try await eval("document.title") == "EN:BONJOUR")
            #expect(try await eval("document.getElementById('link').textContent") == "UN LIEN")
            #expect(try await eval("document.getElementById('link').getAttribute('href')") == "#suite")
            #expect(try await eval("document.getElementById('p').textContent") == "EN:CECI EST UN LIEN ICI.")

            // Adjacent inline elements separated by a whitespace-only text node stay one sentence with space preserved.
            #expect(try await eval("document.getElementById('adj').textContent") == "EN:BONJOUR LE MONDE")

            // Page-world event listener on the translated link still fires.
            _ = try await webView.callAsyncJavaScript("document.getElementById('link').click()", contentWorld: .defaultClient)
            #expect(try await eval("document.body.dataset.clicked") == "1")

            // Inline <code> stays verbatim while surrounding sentence translates as one block.
            #expect(try await eval("document.getElementById('inline-code').textContent") == "npm test")
            #expect(try await eval("document.getElementById('mixed').textContent") == "EN:LANCEZ npm test VITE.")

            // <br> splits into two separate blocks; display:block <a> is its own block; translate="no" stays untouched.
            #expect(try await eval("document.getElementById('br').textContent") == "EN:UNEN:DEUX")
            #expect(try await eval("document.getElementById('blocklink').textContent") == "EN:CARTE")
            #expect(try await eval("document.getElementById('keep').textContent") == "Hop")

            // If the page edits a node after translation, Show Original leaves the page's new text alone.
            _ = try await webView.callAsyncJavaScript("document.getElementById('edited').firstChild.nodeValue = 'PageChanged'",
                                                      contentWorld: .defaultClient)
            await PageTranslation.restore(webView)
            #expect(try await eval("document.title") == "Bonjour")
            #expect(try await eval("document.getElementById('p').textContent") == "Ceci est un lien ici.")
            #expect(try await eval("document.getElementById('mixed').textContent") == "Lancez npm test vite.")
            #expect(try await eval("document.getElementById('edited').textContent") == "PageChanged")
        }
    }
}
