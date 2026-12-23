import Foundation
import Testing
import Translation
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

        private func loadHTML(_ html: String) async throws -> WKWebView {
            let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: .forTests)
            try await PageLoader.load(html, in: webView)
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
            let webView = try await loadHTML(html)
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

        /// macOS is asked for one page's languages at a time, by the window
        /// that shows it. Pages that have moved on are passed over.
        @Test func languagesAreAskedForOnePageAtATimeInItsOwnWindow() throws {
            let browser = Scratch.browser()
            let first = browser.newTab(URL(string: "about:blank#first")), second = browser.newTab(URL(string: "about:blank#second"))
            let gone = browser.newTab(URL(string: "about:blank#gone"))
            let littleID = browser.openLittle(try #require(URL(string: "about:blank#little")))
            let little = try #require(browser.littleTab(littleID))
            defer {
                browser.closeLittle(littleID)
                for tab in [first, second, gone] { browser.close(tab) }
            }
            let arabic = Locale.Language(identifier: "ar"), english = Locale.Language(identifier: "en")
            var runs: [UUID] = []
            for tab in [first, little, gone, second] {
                let state = PageTranslation.State(from: arabic, to: english)
                tab.translation = state
                runs.append(state.id)
                browser.askForLanguages(of: tab, run: state.id, from: arabic, to: english)
            }
            // The first is still waiting for its answer: nobody took its place.
            #expect(browser.translationConsent?.run == runs[0])
            let request = try #require(browser.translationRequest(in: nil))
            #expect(browser.translationRequest(in: littleID) == nil)

            // Little Hop's is asked for there, and not taken for the same request.
            browser.askForNextLanguages()
            #expect(browser.translationConsent?.run == runs[1])
            #expect(browser.translationRequest(in: nil) == nil)
            #expect(try #require(browser.translationRequest(in: littleID)) != request)

            gone.translation = nil
            browser.askForNextLanguages()
            #expect(browser.translationConsent?.run == runs[3])
            #expect(browser.translationRequest(in: nil) != nil)
            browser.askForNextLanguages()
            #expect(browser.translationConsent == nil)

            func ask(_ tab: BrowserTab) {
                let state = PageTranslation.State(from: arabic, to: english)
                tab.translation = state
                browser.askForLanguages(of: tab, run: state.id, from: arabic, to: english)
            }
            // One nobody wants any more doesn't hold up the next.
            ask(first)
            first.translation = nil
            ask(second)
            #expect(browser.translationConsent?.tabID == second.id)
            ask(first)
            browser.endTranslation(of: first)
            #expect(browser.consentsWaiting.isEmpty)
            // Nor does one whose tab closes, with others waiting already.
            ask(first)
            browser.close(second)
            #expect(browser.translationConsent?.tabID == first.id)

            // Kept from Little Hop, a page is asked about in the main window.
            browser.endTranslation(of: first)
            ask(little)
            #expect(browser.translationRequest(in: nil) == nil)
            browser.keepLittle(littleID)
            #expect(browser.translationRequest(in: nil) != nil)
            #expect(browser.translationRequest(in: littleID) == nil)
            browser.close(little)
            #expect(browser.translationConsent == nil)
        }

        @Test func liveTranslationBudgetAndTeardownWork() {
            let translator = PageTranslation.FakeTranslator(target: Locale.Language(identifier: "en"))
            let live = LiveTranslation(run: UUID(), translator: translator)
            let t0 = Date(timeIntervalSinceReferenceDate: 1000)
            #expect(live.availableBudget(now: t0) == LiveTranslation.maxBlocksPerMinute)
            live.consumeBudget(150, now: t0)
            #expect(live.availableBudget(now: t0.addingTimeInterval(30)) == 50)
            live.consumeBudget(60, now: t0.addingTimeInterval(30))
            #expect(live.availableBudget(now: t0.addingTimeInterval(31)) == 0)
            // After 60 seconds, the first 150 expire while the later 60 remain.
            #expect(live.availableBudget(now: t0.addingTimeInterval(61)) == 140)

            let browser = Scratch.browser()
            let tab = browser.newTab(URL(string: "https://example.test/"))
            let state = PageTranslation.State(from: Locale.Language(identifier: "fr"), to: Locale.Language(identifier: "en"))
            tab.translation = state
            tab.liveTranslation = live
            #expect(!live.isStopped)
            // Clearing tab.translation is the single teardown point.
            tab.translation = nil
            #expect(live.isStopped)
            #expect(tab.liveTranslation == nil)
        }

        @Test func dynamicDOMTranslationObservesMutationsGuardsLoopsDefersWhenHiddenAndHealsStaleRuns() async throws {
            let browser = Scratch.browser()
            let tab = browser.newTab(nil)
            let webView = try #require(tab.webView)
            let html = """
                <!doctype html><html lang="fr"><head><title>Bonjour</title></head><body>
                <p id="intro">Bonjour le monde</p>
                <p id="clock">Une minute</p>
                <p id="stubborn">Rester en français</p>
                <div id="feed"></div>
                <script>
                document.body.dataset.pageSeesHandler = String(!!(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.hopTranslate));
                document.addEventListener('test-add-late', function (e) {
                  var p = document.createElement('p');
                  p.id = document.body.dataset.nextId;
                  p.innerHTML = document.body.dataset.nextHtml;
                  document.getElementById('feed').appendChild(p);
                });
                document.addEventListener('test-update-clock', function () {
                  document.getElementById('clock').firstChild.nodeValue = document.body.dataset.nextClock;
                });
                var stubborn = document.getElementById('stubborn');
                new MutationObserver(function () {
                  if (stubborn.firstChild && stubborn.firstChild.nodeValue !== 'Rester en français') {
                    stubborn.firstChild.nodeValue = 'Rester en français';
                  }
                }).observe(stubborn, { characterData: true, childList: true, subtree: true });
                </script>
                </body></html>
                """
            try await PageLoader.load(html, in: webView)

            func eval(_ expr: String) async throws -> String {
                let value = try await webView.callAsyncJavaScript("return String(\(expr))", contentWorld: .defaultClient)
                return value as? String ?? ""
            }
            func addLate(id: String, html: String) async throws {
                _ = try await webView.callAsyncJavaScript(
                    "document.body.dataset.nextId = id; document.body.dataset.nextHtml = html; document.dispatchEvent(new Event('test-add-late'));",
                    arguments: ["id": id, "html": html],
                    contentWorld: .defaultClient
                )
            }
            func updateClock(_ text: String) async throws {
                _ = try await webView.callAsyncJavaScript(
                    "document.body.dataset.nextClock = text; document.dispatchEvent(new Event('test-update-clock'));",
                    arguments: ["text": text],
                    contentWorld: .defaultClient
                )
            }
            func waitUntil(_ timeout: Duration = .seconds(3), _ check: () async throws -> Bool) async throws -> Bool {
                let deadline = ContinuousClock.now + timeout
                while ContinuousClock.now < deadline {
                    if try await check() { return true }
                    try await Task.sleep(for: .milliseconds(50))
                }
                return try await check()
            }

            // Handler is registered in .defaultClient only; the page world cannot see it.
            #expect(try await eval("document.body.dataset.pageSeesHandler") == "false")

            let state = PageTranslation.State(from: Locale.Language(identifier: "fr"), to: Locale.Language(identifier: "en"))
            tab.translation = state
            browser.startLiveTranslation(for: tab, in: webView, run: state.id,
                                         translator: PageTranslation.FakeTranslator(target: state.to), session: nil)
            #expect(try await waitUntil { tab.translation?.finished == true })
            #expect(try await eval("document.getElementById('intro').textContent") == "EN:BONJOUR LE MONDE")

            // Dynamic childList insertion with inline link + characterData update.
            try await addLate(id: "late", html: "Nouveau <a id=\"late-link\" href=\"#n\">lien</a> ici")
            try await updateClock("Deux minutes")
            #expect(try await waitUntil { try await eval("document.getElementById('late').textContent") == "EN:NOUVEAU LIEN ICI" })
            #expect(try await eval("document.getElementById('late-link').textContent") == "LIEN")
            #expect(try await eval("document.getElementById('clock').textContent") == "EN:DEUX MINUTES")

            // Stubborn node hits the 3-in-10s loop guard and stays French without looping.
            try await Task.sleep(for: .milliseconds(1400))
            #expect(try await eval("document.getElementById('stubborn').textContent") == "Rester en français")

            // Hidden tab defers dynamic translation until selected again.
            let other = browser.newTab(URL(string: "about:blank"))
            #expect(browser.selectedTab === other)
            try await addLate(id: "hidden-late", html: "Texte caché")
            #expect(try await waitUntil { tab.liveTranslation?.hasPendingChanges == true })
            #expect(try await eval("document.getElementById('hidden-late').textContent") == "Texte caché")
            browser.select(tab)
            #expect(try await waitUntil { try await eval("document.getElementById('hidden-late').textContent") == "EN:TEXTE CACHÉ" })

            // Stale run notification (as on bfcache restore) self-heals by restoring the page.
            tab.translation = nil
            browser.translationObservedChanges(run: state.id.uuidString, in: webView)
            #expect(try await waitUntil { try await eval("document.getElementById('intro').textContent") == "Bonjour le monde" })
            #expect(try await eval("document.getElementById('late').textContent") == "Nouveau lien ici")
            #expect(try await eval("document.getElementById('clock').textContent") == "Deux minutes")

            // After restore, further DOM additions stay untranslated.
            try await addLate(id: "after-restore", html: "Reste français")
            try await Task.sleep(for: .milliseconds(450))
            #expect(try await eval("document.getElementById('after-restore').textContent") == "Reste français")
        }

        @Test func distributePreservesTranslatorSpaceForNonSpacedLanguages() {
            // Chinese/Japanese/Thai: no whitespace in DOM between segments (spaceBefore == false),
            // but English output inserts a space between "I like" and "cats".
            let cjkOriginals: [PageTranslation.Segment] = [
                .init(text: "我喜欢", skip: false, spaceBefore: false),
                .init(text: "猫", skip: false, spaceBefore: false),
            ]
            let cjkTarget = makeAttributed([
                ("I like", 0), (" ", nil), ("cats", 1),
            ])
            #expect(PageTranslation.distribute(cjkTarget, originals: cjkOriginals) == ["I like ", "cats"])

            // Preceding segment is a skip segment: attach the needed space to the following non-skip segment.
            let skipPrefixOriginals: [PageTranslation.Segment] = [
                .init(text: "cat", skip: true, spaceBefore: false),
                .init(text: "很好", skip: false, spaceBefore: false),
            ]
            let skipPrefixTarget = makeAttributed([
                ("cat", 0), (" ", nil), ("is good", 1),
            ])
            #expect(PageTranslation.distribute(skipPrefixTarget, originals: skipPrefixOriginals) == ["cat", " is good"])
        }

        @Test func staleRunRestoreDoesNotClobberActiveRunAndSkipAncestorsStayUntranslated() async throws {
            let html = """
                <!doctype html><html lang="fr"><head><title>Bonjour</title></head><body>
                <p id="p">Bonjour</p>
                <span id="no" translate="no"></span>
                </body></html>
                """
            let webView = try await loadHTML(html)
            let staleRun = UUID()
            let activeRun = UUID()
            let translator = PageTranslation.FakeTranslator(target: Locale.Language(identifier: "en"))
            try await PageTranslation.run(in: webView, run: activeRun, stillWanted: { true }, translator: translator)

            // A late restore for an earlier run ID must leave the active run translated.
            await PageTranslation.restore(webView, onlyRun: staleRun.uuidString)
            let pText = try await webView.callAsyncJavaScript("return document.getElementById('p').textContent",
                                                              contentWorld: .defaultClient) as? String
            #expect(pText == "EN:BONJOUR")

            // A block element dynamically inserted inside <span translate="no"> must not be collected.
            _ = try await webView.callAsyncJavaScript(
                "var d = document.createElement('div'); d.id = 'nested'; d.textContent = 'Ne pas traduire'; document.getElementById('no').appendChild(d);",
                contentWorld: .defaultClient
            )
            try await Task.sleep(for: .milliseconds(50))
            let pending = try await PageTranslation.pendingBlocks(in: webView, run: activeRun)
            #expect(pending.isEmpty)
        }

        @Test func realSystemAttributedTranslationKeepsCodableSegmentAttributesIfInstalled() async throws {
            let fr = Locale.Language(identifier: "fr")
            let en = Locale.Language(identifier: "en")
            guard await LanguageAvailability().status(from: fr, to: en) == .installed else { return }
            guard #available(macOS 26.4, *) else { return }
            let session = TranslationSession(installedSource: fr, target: en)
            defer { session.cancel() }
            let segments: [PageTranslation.Segment] = [
                .init(text: "Ceci est", skip: false, spaceBefore: false),
                .init(text: "un lien", skip: false, spaceBefore: true),
                .init(text: "ici.", skip: false, spaceBefore: true),
            ]
            let source = PageTranslation.attributedSource(for: segments)
            let response = try await session.translate(source)
            let target = try #require(response.attributedTargetText)
            let distributed = PageTranslation.distribute(target, originals: segments)
            #expect(distributed != nil)
            #expect(distributed?.count == 3)
        }
    }
}
