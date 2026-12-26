import AppKit
import SwiftUI
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// What goes over one page and stays with it: Reader and page source, the
    /// find bar and the password card, in the main window, a peek and Little Hop.
    @MainActor @Suite(.serialized) struct PageCardTests {
        init() { _ = Scratch.folder }

        private func waitUntil(_ seconds: Double = 10, _ condition: () async -> Bool) async -> Bool {
            let end = Date.now.addingTimeInterval(seconds)
            while Date.now < end {
                if await condition() { return true }
                try? await Task.sleep(for: .milliseconds(30))
            }
            return await condition()
        }

        /// macOS's full screen, as far as a view can tell.
        private final class FullScreenWindow: NSWindow {
            var full = true
            var escapes = 0
            override var styleMask: NSWindow.StyleMask {
                get { full ? super.styleMask.union(.fullScreen) : super.styleMask }
                set { super.styleMask = newValue }
            }
            override func cancelOperation(_ sender: Any?) { escapes += 1 }
        }

        private func window(_ view: some View) -> FullScreenWindow {
            let window = FullScreenWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
                                          styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view)
            window.contentView?.layoutSubtreeIfNeeded()
            return window
        }

        // MARK: - Reader's text size

        @Test func changingReadersTextSizeKeepsYourPlace() async throws {
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            let tab = browser.newTab(URL(string: "about:blank#article"))
            let paragraphs = (1...60).map { "<p id=\"p\($0)\">\($0). " + String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 8) + "</p>" }
            let page = ReaderPage(tabID: tab.id, title: "Long", byline: "", site: "example.test", html: paragraphs.joined(), baseURL: nil)
            let window = window(ReaderCard(page: page).environment(browser))
            defer {
                window.contentView = nil
                window.close()
                browser.close(tab)
            }
            let view = try #require(browser.readerWebView)
            func number(_ script: String) async -> Double {
                (try? await view.callAsyncJavaScript("return " + script, contentWorld: .defaultClient) as? Double) ?? -1
            }
            func size() async -> Double { await number("parseFloat(getComputedStyle(document.querySelector('p') || document.body).fontSize)") }
            /// The paragraph at the top of the view, and how far through it that is.
            let place = """
                (() => { for (const p of document.querySelectorAll('p')) {
                  const box = p.getBoundingClientRect();
                  if (box.bottom > 0) return parseInt(p.id.slice(1)) + Math.max(0, -box.top / box.height);
                } return -1 })()
                """
            let start = browser.settings.readerFontSize
            try #require(await waitUntil { await number("document.querySelectorAll('p').length") == 60 })
            #expect(await size() == Double(start))
            _ = try await view.callAsyncJavaScript("var p = document.getElementById('p30'); scrollTo(0, p.offsetTop + p.offsetHeight / 2)",
                                                   contentWorld: .defaultClient)
            let before = await number(place)
            try #require(before > 30 && before < 31)

            for change in [1, 1, 1, -1, -1, -1, -1] {
                browser.settings.readerFontSize += change
                let wanted = Double(browser.settings.readerFontSize)
                #expect(await waitUntil { await size() == wanted })
                #expect(abs(await number(place) - before) < 0.15)
            }
            // Text with no paragraphs around it keeps its place too.
            _ = try await view.callAsyncJavaScript("""
                var block = document.createElement('div'); block.id = 'plain';
                block.textContent = 'Plain words in one long block, line after line. '.repeat(600);
                document.getElementById('p30').before(block);
                scrollTo(0, block.offsetTop + block.offsetHeight / 2);
                """, contentWorld: .defaultClient)
            let through = "(() => { const box = document.getElementById('plain').getBoundingClientRect(); return -box.top / box.height })()"
            for change in [2, 2, -3] {
                browser.settings.readerFontSize += change
                let wanted = Double(browser.settings.readerFontSize)
                #expect(await waitUntil { await size() == wanted })
                #expect(abs(await number(through) - 0.5) < 0.01)
            }
            // From the top, it stays at the top.
            _ = try await view.callAsyncJavaScript("scrollTo(0, 0)", contentWorld: .defaultClient)
            browser.settings.readerFontSize = 24
            #expect(await waitUntil { await size() == 24 })
            #expect(await number("scrollY") == 0)
        }

        // MARK: - Escape in full screen

        @Test func escapeInReaderSourceAndAPeekStaysInFullScreen() throws {
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            let tab = browser.newTab(URL(string: "about:blank#page"))
            defer { browser.close(tab) }
            func check(_ view: some View, _ find: () -> NSView?) throws {
                let window = window(view.environment(browser))
                defer {
                    window.contentView = nil
                    window.close()
                }
                let responder = try #require(find())
                #expect(responder.window === window)
                responder.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: nil)
                #expect(window.escapes == 0)
                // Not in full screen, it goes on to whatever else wants it.
                window.full = false
                responder.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: nil)
                #expect(window.escapes == 1)
            }
            let article = ReaderPage(tabID: tab.id, title: "A", byline: "", site: "", html: "<p>Text</p>", baseURL: nil)
            try check(ReaderCard(page: article)) { browser.readerWebView }
            let source = SourcePage(tabID: tab.id, url: nil, text: "<p>Text</p>", truncated: false, live: false)
            try check(SourceCard(page: source)) { browser.sourceWebView }
            // A peek's page and a Little Hop window's sit in the same container.
            let page = try #require(tab.webView)
            try check(PeekWeb(webView: page)) { page.superview }
        }

        // MARK: - The find bar

        @Test func findStaysWithThePageItWasOpenedFor() throws {
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            let main = browser.newTab(URL(string: "about:blank#main"))
            let id = browser.openLittle(try #require(URL(string: "about:blank#little")))
            let little = try #require(browser.littleTab(id))
            browser.showFind()
            #expect(browser.showsFind(over: main))

            // A small window comes up in front: the bar stays where it was.
            browser.activeLittleID = id
            #expect(browser.showsFind(over: main))
            #expect(!browser.showsFind(over: little))
            // Asked for there, it goes there.
            browser.showFind()
            #expect(browser.showsFind(over: little))
            #expect(!browser.showsFind(over: main))
            // And stays there when the main window is in front, whatever it shows.
            browser.activeLittleID = nil
            #expect(browser.showsFind(over: little))
            let other = browser.newTab(URL(string: "about:blank#other"))
            #expect(browser.showsFind(over: little))
            #expect(!browser.showsFind(over: other))
            // It goes with its window.
            browser.closeLittle(id)
            #expect(!browser.findVisible)

            // In the main window it still goes as you open another tab.
            browser.showFind()
            #expect(browser.showsFind(over: other))
            browser.select(main)
            #expect(!browser.findVisible)
        }

        @Test func aPeekHasAFindBarOfItsOwn() throws {
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            let main = browser.newTab(URL(string: "about:blank#main"))
            browser.showFind()
            browser.peek(try #require(URL(string: "about:blank#peek")), from: main)
            let peek = try #require(browser.peek)
            #expect(browser.showsFind(over: main))
            #expect(!browser.showsFind(over: peek))
            browser.showFind()
            #expect(browser.showsFind(over: peek))
            browser.closePeek()
            #expect(!browser.findVisible)
        }

        @Test func aSearchInAnotherWindowLeavesTheBarsAnswerAlone() async throws {
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            let main = browser.newTab(URL(string: "about:blank#main"))
            let id = browser.openLittle(try #require(URL(string: "about:blank#little")))
            let little = try #require(browser.littleTab(id))
            for (tab, text) in [(main, "ferry"), (little, "bus")] {
                let page = try #require(tab.webView)
                #expect(await waitUntil {
                    (try? await page.callAsyncJavaScript("document.body.textContent = text; return location.hash !== ''",
                                                         arguments: ["text": text], contentWorld: .defaultClient) as? Bool) == true
                })
            }
            browser.showFind()
            browser.findQuery = "ferry"
            browser.find(backwards: false)
            browser.activeLittleID = id
            browser.find(backwards: false)
            // Searches answer in turn: one more, seen to finish, comes after both.
            var isAnswered = false
            little.webView?.find("ferry", configuration: WKFindConfiguration()) { _ in isAnswered = true }
            #expect(await waitUntil { isAnswered })
            #expect(!browser.findMissed)
            // The bar's own search says so, and moving the bar starts afresh.
            browser.showFind()
            browser.find(backwards: false)
            #expect(await waitUntil { browser.findMissed })
            browser.activeLittleID = nil
            browser.showFind()
            #expect(!browser.findMissed)
        }

        @Test func closingFindOverReaderGivesReaderTheKeys() async throws {
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            let tab = browser.newTab(URL(string: "about:blank#page"))
            let article = ReaderPage(tabID: tab.id, title: "A", byline: "", site: "", html: "<p>Text</p>", baseURL: nil)
            browser.reader = article
            let page = try #require(tab.webView)
            let window = window(ZStack { PeekWeb(webView: page); ReaderCard(page: article) }.environment(browser))
            defer {
                window.contentView = nil
                window.close()
            }
            let reader = try #require(browser.readerWebView)
            #expect(page.window === window)
            browser.showFind()
            window.makeFirstResponder(nil)
            browser.findVisible = false
            #expect(await waitUntil { window.firstResponder === reader })
        }

        // MARK: - The password card

        private func offering(_ browser: Browser) -> [String] {
            browser.allPages.filter(browser.offersPassword).compactMap { $0.url?.fragment() }.sorted()
        }

        @Test func aSaveCardStaysWithThePageYouSignedInOn() throws {
            Passwords.all().forEach(Passwords.delete)
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            let main = browser.newTab(URL(string: "about:blank#main"))
            let id = browser.openLittle(try #require(URL(string: "about:blank#little")))
            let little = try #require(browser.littleTab(id))
            browser.signInSent(host: "main.example", username: "ada", password: "pw", in: try #require(main.webView))
            #expect(offering(browser) == ["main"])
            browser.activeLittleID = id
            #expect(offering(browser) == ["main"])

            // One from the small window stays in it, whatever the main window does.
            browser.signInSent(host: "little.example", username: "ada", password: "pw", in: try #require(little.webView))
            #expect(offering(browser) == ["little"])
            browser.activeLittleID = nil
            #expect(offering(browser) == ["little"])
            _ = browser.newTab(URL(string: "about:blank#other"))
            #expect(offering(browser) == ["little"])
            // The window closes: the password can still be saved, in the main one.
            browser.closeLittle(id)
            #expect(browser.passwordOffer != nil)
            #expect(offering(browser) == ["other"])
            // The main window's own goes as you open another tab.
            browser.select(main)
            #expect(browser.passwordOffer == nil)
        }

        @Test func aSaveCardFollowsItsPageIntoTheMainWindow() throws {
            Passwords.all().forEach(Passwords.delete)
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            let main = browser.newTab(URL(string: "about:blank#main"))
            func send(from tab: BrowserTab) throws {
                browser.signInSent(host: "site.example", username: "ada", password: "pw", in: try #require(tab.webView))
            }
            let id = browser.openLittle(try #require(URL(string: "about:blank#little")))
            let little = try #require(browser.littleTab(id))
            try send(from: main)
            // The same sign-in sent again from another page: the card goes there.
            browser.activeLittleID = id
            try send(from: little)
            #expect(offering(browser) == ["little"])
            browser.keepLittle(id)
            #expect(browser.selectedTab === little)
            #expect(offering(browser) == ["little"])

            for keep in [browser.keepPeek, browser.keepPeekInSplit] {
                browser.select(main)
                #expect(browser.passwordOffer == nil)
                browser.peek(try #require(URL(string: "about:blank#peek")), from: main)
                try send(from: try #require(browser.peek))
                keep()
                #expect(browser.peek == nil)
                #expect(offering(browser) == ["peek"])
            }
        }

        @Test func movingATabAwayTakesItsCardsWithIt() throws {
            Passwords.all().forEach(Passwords.delete)
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            let start = browser.currentSpace
            let other = browser.createSpace(name: "Other", tint: .green, profileID: start.profileID)
            browser.switchToSpace(start)
            _ = browser.newTab(URL(string: "about:blank#stays"))
            let moved = browser.newTab(URL(string: "about:blank#moved"))
            browser.signInSent(host: "site.example", username: "ada", password: "pw", in: try #require(moved.webView))
            browser.showFind()
            #expect(offering(browser) == ["moved"])
            browser.moveToSpace(.tab(moved.id), to: other)
            #expect(browser.selectedTab?.url?.fragment() == "stays")
            #expect(browser.passwordOffer == nil)
            #expect(!browser.findVisible)
        }

        @Test func aFillCardStaysWithItsFormAndGoesWithIt() async throws {
            Passwords.all().forEach(Passwords.delete)
            defer { Passwords.all().forEach(Passwords.delete) }
            #expect(Passwords.save("pw", for: Credential(host: "main.example", username: "ada")))
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            let main = browser.newTab(URL(string: "about:blank#main"))
            let id = browser.openLittle(try #require(URL(string: "about:blank#little")))
            let little = try #require(browser.littleTab(id))
            let page = try #require(main.webView)
            let catcher = FrameCatcher()
            page.configuration.userContentController.add(catcher, contentWorld: .defaultClient, name: "frame")
            try #require(await waitUntil {
                _ = try? await page.evaluateJavaScript("webkit.messageHandlers.frame.postMessage(1)", in: nil, contentWorld: .defaultClient)
                return catcher.frame != nil
            })
            let frame = try #require(catcher.frame)
            // A card to save, left open in the small window, doesn't keep this one away.
            browser.activeLittleID = id
            browser.signInSent(host: "little.example", username: "ada", password: "pw", in: try #require(little.webView))
            #expect(offering(browser) == ["little"])
            browser.activeLittleID = nil
            browser.signInFocused(host: "main.example", frame: frame, in: page)
            #expect(browser.passwordOffer == .fill(host: "main.example", accounts: [Credential(host: "main.example", username: "ada")]))
            #expect(offering(browser) == ["main"])
            // One over its own page does.
            browser.signInSent(host: "main.example", username: "bob", password: "pw", in: page)
            let save = browser.passwordOffer
            browser.signInFocused(host: "main.example", frame: frame, in: page)
            #expect(browser.passwordOffer == save)
            browser.dismissPasswordOffer()
            browser.signInFocused(host: "main.example", frame: frame, in: page)
            browser.activeLittleID = id
            #expect(offering(browser) == ["main"])
            // Another page going somewhere leaves it; its own takes it along,
            // even behind the small window.
            browser.pageNavigated(little)
            #expect(offering(browser) == ["main"])
            browser.pageNavigated(main)
            #expect(browser.passwordOffer == nil)
            #expect(browser.fillTarget == nil)
        }

        private final class FrameCatcher: NSObject, WKScriptMessageHandler {
            var frame: WKFrameInfo?
            func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
                frame = message.frameInfo
            }
        }
    }
}
