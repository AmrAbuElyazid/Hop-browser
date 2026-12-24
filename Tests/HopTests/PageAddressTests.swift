import Darwin
import Foundation
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// A tab shows the address of the page that's on screen: a page can't
    /// put its own content under another site's.
    @MainActor @Suite(.serialized) struct PageAddressTests {
        init() { _ = Scratch.folder }

        /// A page, and a site at `silent` that takes connections and never answers.
        private final class Fixture {
            let server: LinkTestServer
            let silent: String
            let browser = Scratch.browser()
            private let socket: Int32

            init() throws {
                server = try LinkTestServer(pages: [
                    "/page.html": "<!doctype html><title>Page</title><p>Here",
                    "/next.html": "<!doctype html><title>Next</title><p>There",
                ])
                let (socket, port) = try LoopbackListener.listen(on: AF_INET, port: 0)
                self.socket = socket
                // Another site than the page's.
                silent = "https://localhost:\(port)/"
            }

            func address(_ path: String) throws -> URL { try #require(URL(string: server.baseURL + path)) }

            func open(_ path: String = "/page.html") async throws -> BrowserTab {
                let tab = browser.newTab(try address(path))
                try #require(await until { tab.webView?.title == "Page" && tab.webView?.isLoading == false })
                tab.webView?.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
                return tab
            }

            /// Opened by a script of `tab`'s page, which keeps it as `w`.
            func popup(from tab: BrowserTab, to address: String) async throws -> BrowserTab {
                let before = Set(browser.tabs.keys)
                try await script("window.w = window.open('\(address)')", in: tab)
                try #require(await until { browser.tabs.count > before.count })
                return try #require(browser.tabs.values.first { !before.contains($0.id) })
            }

            @discardableResult
            func script(_ source: String, in tab: BrowserTab) async throws -> String? {
                try await #require(tab.webView).evaluateJavaScript("String((() => { \(source) })())", in: nil, contentWorld: .page) as? String
            }

            func until(_ condition: () -> Bool) async -> Bool {
                let deadline = ContinuousClock.now + .seconds(10)
                while !condition() {
                    if ContinuousClock.now >= deadline { return false }
                    try? await Task.sleep(for: .milliseconds(20))
                }
                return true
            }

            func close() {
                for tab in Array(browser.tabs.values) { browser.close(tab) }
                server.stop()
                Darwin.close(socket)
            }
        }

        @Test func aPageKeepsItsAddressUntilTheNextOneShows() async throws {
            let fixture = try Fixture()
            defer { fixture.close() }
            let tab = try await fixture.open()
            let page = try fixture.address("/page.html"), next = try fixture.address("/next.html")
            try await fixture.script("location.href = '\(fixture.silent)'", in: tab)
            try #require(await fixture.until { tab.webView?.url?.absoluteString == fixture.silent })
            #expect(tab.url == page)
            #expect(tab.webView?.shownURL == page)

            // Its own changes to its address still show, and the next page's.
            tab.webView?.stopLoading()
            try await fixture.script("history.pushState(0, '', '#here')", in: tab)
            #expect(await fixture.until { tab.url?.fragment() == "here" })
            try await fixture.script("location.href = '/next.html'", in: tab)
            #expect(await fixture.until { tab.url == next && tab.title == "Next" })
            // The page it left keeps its title in the history.
            let history = fixture.browser.history(for: fixture.browser.currentSpace.profileID)
            #expect(history.search("page.html", limit: 5).first { $0.url.path() == "/page.html" }?.title == "Page")
        }

        @Test func anAddressYouTypedShowsAtOnce() async throws {
            let fixture = try Fixture()
            defer { fixture.close() }
            let tab = try await fixture.open()
            let page = try fixture.address("/page.html"), elsewhere = fixture.silent + "typed"
            // A page can only stop a load to its own site.
            for (address, takesOver) in [(elsewhere, "location.href = '\(fixture.silent)other'"),
                                         (elsewhere.replacing("localhost", with: "127.0.0.1"), "window.stop()")] {
                let typed = try #require(URL(string: address))
                fixture.browser.load(typed, in: tab)
                #expect(tab.url == typed)
                try await Task.sleep(for: .milliseconds(200))
                #expect(tab.url == typed)
                // The page calls it off, or goes elsewhere instead.
                try await fixture.script(takesOver, in: tab)
                #expect(await fixture.until { tab.url == page }, "\(takesOver)")
                try await Task.sleep(for: .milliseconds(200))
                #expect(tab.url == page, "\(takesOver)")
            }
        }

        /// You type an address, and stay when the page asks. WebKit can still
        /// say the page is on its way there, and the page can keep Hop from
        /// putting that right (history has a limit on changes).
        @Test(arguments: [false, true])
        func stayingShowsThePagesAddressAgain(onAnotherSite: Bool) async throws {
            let server = try LinkTestServer(pages: ["/draft.html": """
                <!doctype html><title>Draft</title><style>body { margin: 0 } a { display: block; height: 36px }</style>
                <a id="row" href="#" onclick="return false">something</a>
                <script>
                  addEventListener('load', () => { try { for (;;) history.replaceState(0, '') } catch {} })
                  addEventListener('beforeunload', (e) => { e.preventDefault(); e.returnValue = '' })
                </script>
                """])
            defer { server.stop() }
            let address = try #require(URL(string: server.baseURL + "/draft.html"))
            let page = try await LinkPage(address, rows: ["row"], visible: true)
            defer { page.close() }
            try await page.click("row")
            _ = try await page.webView.callAsyncJavaScript("await new Promise((done) => setTimeout(done, 100))", contentWorld: .defaultClient)
            let typed = onAnotherSite ? "http://localhost:\(try LoopbackListener.closedPort())/typed" : server.baseURL + "/typed"
            page.browser.load(try #require(URL(string: typed)), in: page.tab)
            let deadline = ContinuousClock.now + .seconds(10)
            while page.window.attachedSheet == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            page.window.endSheet(try #require(page.window.attachedSheet), returnCode: .alertSecondButtonReturn)
            try await Task.sleep(for: .milliseconds(300))
            #expect(page.webView.url?.absoluteString == typed)
            #expect(page.tab.url == address)
        }

        private final class FrameCatcher: NSObject, WKScriptMessageHandler {
            var frame: WKFrameInfo?
            func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
                frame = message.frameInfo
            }
        }

        /// A site you let have your location, in a frame of a page that's on
        /// its way to that site.
        @Test func aPageOnItsWayToASiteDoesntPassForIt() async throws {
            let site = try LoopbackListener()
            defer { site.stop() }
            // Answers for /frame, and never for the rest.
            site.start(on: DispatchQueue(label: "sh.amr.hop.tests.location")) { client in
                var buffer = [UInt8](repeating: 0, count: 4096)
                let count = Darwin.read(client, &buffer, buffer.count)
                guard String(decoding: buffer[0..<max(0, count)], as: UTF8.self).hasPrefix("GET /frame ") else { return }
                let body = "<script>webkit.messageHandlers.frame.postMessage(1)</script>"
                let answer = Array("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8)
                _ = Darwin.write(client, answer, answer.count)
                Darwin.close(client)
            }
            let fixture = try Fixture()
            defer { fixture.close() }
            let tab = try await fixture.open(), catcher = FrameCatcher()
            let webView = try #require(tab.webView), controller = try #require(tab.controller)
            webView.configuration.userContentController.add(catcher, contentWorld: .page, name: "frame")
            try await fixture.script("document.body.append(Object.assign(document.createElement('iframe'), { src: 'http://localhost:\(site.port)/frame' }))", in: tab)
            try #require(await fixture.until { catcher.frame != nil })
            let frame = try #require(catcher.frame)
            fixture.browser.updateSite("localhost") { $0.location = true }
            defer { fixture.browser.updateSite("localhost") { $0.location = nil } }

            try await fixture.script("location.href = 'http://localhost:\(site.port)/never'", in: tab)
            try #require(await fixture.until { webView.url?.path() == "/never" })
            let decision = await withCheckedContinuation { answer in
                controller.askedForLocation(webView, origin: frame.securityOrigin, frame: frame) { answer.resume(returning: $0) }
            }
            #expect(decision == .deny)
        }

        @Test func aWindowAPageCanWriteInIsBlankUntilItsPageShows() async throws {
            let fixture = try Fixture()
            defer { fixture.close() }
            let tab = try await fixture.open()
            let popup = try await fixture.popup(from: tab, to: fixture.silent)
            try await fixture.script("w.document.body.textContent = 'Not that site'", in: tab)
            #expect(try await fixture.script("return document.body.textContent", in: popup) == "Not that site")
            try #require(await fixture.until { popup.webView?.url?.absoluteString == fixture.silent })
            #expect(popup.url == .blank)

            let next = try fixture.address("/next.html")
            try await fixture.script("w.location = '\(next.absoluteString)'", in: tab)
            #expect(await fixture.until { popup.url == next && popup.webView?.isLoading == false })
            // Nor is it blank again as it wakes.
            fixture.browser.sleep(popup)
            fixture.browser.wake(popup)
            #expect(!popup.openerWrites)
            popup.controller?.settleAddress()
            #expect(popup.url == next)
        }

        @Test func aPageCantWriteInTheCardForAnother() async throws {
            let fixture = try Fixture()
            defer { fixture.close() }
            let tab = try await fixture.open()
            let refused = "http://127.0.0.1:\(try LoopbackListener.closedPort())/"
            let popup = try await fixture.popup(from: tab, to: refused)
            try #require(await fixture.until { popup.url?.absoluteString == refused && popup.webView?.isLoading == false })
            let written = try await fixture.script("""
                try { w.document.body.textContent = 'Not that site'; return 'written' } catch (error) { return error.name }
                """, in: tab)
            #expect(written == "SecurityError")
            #expect(try await fixture.script("return document.getElementById('retry')?.textContent", in: popup) == "Try Again")
            // The card's address stands for it only while it's there.
            try await fixture.script("w.location = '\(fixture.silent)'", in: tab)
            try #require(await fixture.until { popup.webView?.url?.absoluteString == fixture.silent })
            #expect(popup.url?.absoluteString == refused)
        }
    }
}
