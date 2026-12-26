import AppKit
import Darwin
import Foundation
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// Pages that crash again and again, ask for a password, or stay after a
    /// link on them turned out to be a file.
    @MainActor @Suite(.serialized) struct PageRecoveryTests {
        private static let style = "<style>body { margin: 0; font: 16px monospace } a { display: block; height: 36px; width: 600px }</style>"

        private func eventually(_ timeout: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while !condition() {
                if ContinuousClock.now >= deadline { return false }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return true
        }

        // MARK: - Crashes

        @Test func aPageThatLoadsAndThenCrashesThreeTimesSaysSo() async throws {
            let server = try LinkTestServer(pages: ["/": "<title>Crashes</title><p>Hello"])
            defer { server.stop() }
            let page = try await LinkPage(URL(string: server.baseURL + "/")!, rows: ["row"], visible: true)
            defer { page.close() }
            let view = try #require(page.webView as? PageView)

            for crash in 1...3 {
                #expect(await eventually { !view.isLoading && page.tab.title == "Crashes" }, "before crash \(crash)")
                // This test's own page, and nothing else's.
                let process = try #require(WebProcess.id(of: view))
                #expect(kill(process, SIGKILL) == 0)
                if crash < 3 {
                    #expect(await eventually { server.hits("/") == crash + 1 && !view.isLoading }, "loaded again after crash \(crash)")
                    #expect(view.failedURL == nil, "no card after crash \(crash)")
                }
            }
            #expect(await eventually { view.failedURL != nil && view.title == PageError.title(.crashed) && !view.isLoading })
            #expect(server.hits("/") == 3)
            // Reload still tries it again.
            Browser.reload(view, of: page.tab, byYou: true)
            #expect(await eventually { server.hits("/") == 4 && view.failedURL == nil && !view.isLoading })
        }

        @Test func aSitesCrashesDontCountAgainstTheNextOne() async throws {
            let server = try LinkTestServer(pages: ["/": "<title>Crashes</title>", "/next": "<title>Next</title>"])
            defer { server.stop() }
            let page = try await LinkPage(URL(string: server.baseURL + "/")!, rows: ["row"], visible: true)
            defer { page.close() }
            let view = try #require(page.webView as? PageView)
            func crash(_ path: String, hits: Int) async throws {
                let process = try #require(WebProcess.id(of: view))
                #expect(kill(process, SIGKILL) == 0)
                #expect(await eventually { server.hits(path) == hits && !view.isLoading }, "\(path) loaded again")
            }
            try await crash("/", hits: 2)
            try await crash("/", hits: 3)
            view.load(URLRequest(url: URL(string: "http://localhost:\(server.port)/next")!))
            #expect(await eventually { page.tab.title == "Next" && !view.isLoading })
            try await crash("/next", hits: 2)
            #expect(view.failedURL == nil)
        }

        // MARK: - Signing in to a site

        private func signIn(over window: NSWindow, name: String = "hop", password: String = "secret") throws {
            let sheet = try #require(window.attachedSheet)
            func fields(in view: NSView) -> [NSTextField] {
                ((view as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? []) + view.subviews.flatMap(fields)
            }
            let all = fields(in: try #require(sheet.contentView))
            try #require(all.first { !($0 is NSSecureTextField) }).stringValue = name
            try #require(all.first { $0 is NSSecureTextField }).stringValue = password
            window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        }

        /// A tab behind the page in front, opened on a page that wants a password.
        private func openBehind(_ page: LinkPage, _ url: String) async throws -> (tab: BrowserTab, view: WKWebView) {
            page.browser.openInNewTab(URL(string: url)!, from: page.tab, background: true)
            let tab = try #require(page.browser.tabs.values.first { $0 !== page.tab })
            return (tab, try #require(tab.webView))
        }

        /// The tab's page takes the window's place, as when you go to it.
        private func show(_ opened: (tab: BrowserTab, view: WKWebView), in page: LinkPage) {
            page.browser.select(opened.tab)
            opened.view.frame = page.webView.frame
            page.window.contentView = opened.view
        }

        @Test func aPageOpenedBehindAsksForItsPasswordOnceYouGoToIt() async throws {
            let server = try LinkTestServer(pages: ["/": "<title>Front</title>", "/private/page": "<title>Members</title>"])
            defer { server.stop() }
            let page = try await LinkPage(URL(string: server.baseURL + "/")!, rows: ["row"], visible: true)
            defer { page.close() }
            let opened = try await openBehind(page, server.baseURL + "/private/page")

            #expect(await eventually { server.hits("/private/page") == 1 })
            try await Task.sleep(for: .milliseconds(600))
            #expect(page.window.attachedSheet == nil, "not asked over another tab")
            #expect(opened.tab.title != "Unauthorized", "not given up on either")

            show(opened, in: page)
            #expect(await eventually { page.window.attachedSheet != nil })
            try signIn(over: page.window)
            #expect(await eventually { opened.tab.title == "Members" })
        }

        @Test func aPageThatWaitsToAskIsLetGoWhenItsLoadIs() async throws {
            let server = try LinkTestServer(pages: ["/": "<title>Front</title>", "/other": "<title>Other</title>",
                                                    "/private/page": "<title>Members</title>"])
            defer { server.stop() }
            let page = try await LinkPage(URL(string: server.baseURL + "/")!, rows: ["row"], visible: true)
            defer { page.close() }
            let opened = try await openBehind(page, server.baseURL + "/private/page")
            #expect(await eventually { server.hits("/private/page") == 1 })
            try await Task.sleep(for: .milliseconds(300))

            // Going elsewhere before it's been asked: nothing left to ask.
            opened.view.load(URLRequest(url: URL(string: server.baseURL + "/other")!))
            #expect(await eventually { opened.tab.title == "Other" })
            show(opened, in: page)
            try await Task.sleep(for: .milliseconds(800))
            #expect(page.window.attachedSheet == nil)
            #expect(opened.tab.title == "Other")
        }

        @Test func aPictureThatWantsAPasswordDoesntHoldUpAPageOpenedBehind() async throws {
            let server = try LinkTestServer(pages: ["/": "<title>Front</title>",
                                                    "/album": "<title>Album</title><img src='/private/picture'>"])
            defer { server.stop() }
            let page = try await LinkPage(URL(string: server.baseURL + "/")!, rows: ["row"], visible: true)
            defer { page.close() }
            let opened = try await openBehind(page, server.baseURL + "/album")
            #expect(await eventually { server.hits("/private/picture") == 1 })
            #expect(await eventually(.seconds(3)) { !opened.view.isLoading && opened.tab.title == "Album" })
        }

        // MARK: - The blocker, after a link that's a file

        @Test func aLinkToAFileLeavesThePagesBlockerAsItWas() async throws {
            let blocker = Blocker.shared
            blocker.compile()
            await withCheckedContinuation { done in blocker.whenReady(timeout: 10) { done.resume() } }
            let server = try LinkTestServer(pages: [
                "/": """
                    <!doctype html><title>Links</title>\(Self.style)
                    <a id="file" data-other="/file.csv">a file on another site</a>
                    <a id="sentOn" href="/sent-on">one it's sent on to</a>
                    <a id="nothing" data-other="/nothing">no answer to show</a>
                    <a id="page" data-other="/page.html">a page there</a>
                    <script>
                      for (const a of document.querySelectorAll('[data-other]')) a.href = 'http://localhost:' + location.port + a.dataset.other;
                    </script>
                    """,
                "/page.html": "<title>Page</title>",
            ], redirects: ["/sent-on": "//localhost/sent.csv"])
            defer { server.stop() }
            let page = try await LinkPage(URL(string: server.baseURL + "/")!, rows: ["file", "sentOn", "nothing", "page"])
            defer { page.close() }
            let rules = page.webView.configuration.userContentController
            page.browser.updateSite("localhost") { $0.blockerOff = true }
            #expect(blocker.isOn(rules))

            for (id, path) in [("file", "/file.csv"), ("sentOn", "/sent.csv"), ("nothing", "/nothing")] {
                try await page.click(id)
                #expect(await eventually { server.hits(path) == 1 && !page.webView.isLoading }, "\(id): asked for")
                #expect(await eventually(.seconds(3)) { blocker.isOn(rules) }, "\(id): on again for the page that stayed")
                #expect(page.webView.shownURL?.path == "/")
            }

            // A page there has its own site's choice, even when it takes the
            // place of a load that hadn't answered.
            page.webView.load(URLRequest(url: URL(string: server.baseURL + "/slow")!))
            #expect(await eventually { server.hits("/slow") == 1 })
            page.webView.load(URLRequest(url: URL(string: "http://localhost:\(server.port)/page.html")!))
            #expect(await eventually { page.tab.title == "Page" && !page.webView.isLoading })
            #expect(!blocker.isOn(rules))
        }
    }
}
