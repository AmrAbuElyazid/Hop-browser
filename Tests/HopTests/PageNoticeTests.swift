import AppKit
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// What comes up beside a page: the link under the pointer, and the
    /// questions a page asks on a card instead of a sheet.
    @MainActor @Suite(.serialized) struct PageNoticeTests {
        init() { _ = Scratch.folder }

        private func waitUntil(_ seconds: Double = 3, _ condition: () -> Bool) async -> Bool {
            let end = Date.now.addingTimeInterval(seconds)
            while Date.now < end {
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(30))
            }
            return condition()
        }

        /// What WebKit hands over for the element under the pointer
        /// (`_WKHitTestResult`), as far as the pill reads it.
        private final class FakeHit: NSObject {
            @objc let absoluteLinkURL: URL?
            init(_ link: String?) { absoluteLinkURL = link.flatMap(URL.init(string:)) }
        }

        // WebKit only hit-tests a pointer move for a page whose window is
        // active, which a test's never is; so what WebKit says is handed to
        // the tab's controller here directly, as WebKit hands it over.
        @Test func theLinkUnderThePointerReachesItsTab() throws {
            let browser = Scratch.browser()
            let tab = browser.newTab(URL(string: "about:blank#links"))
            browser.wake(tab)
            defer { browser.close(tab) }
            let webView = try #require(tab.webView)
            let controller = try #require(tab.controller)
            #expect(controller.responds(to: NSSelectorFromString("_webView:mouseDidMoveOverElement:withFlags:userInfo:")))

            controller.pointerMoved(webView, over: FakeHit("https://example.test/docs/page"), flags: [], userInfo: nil)
            #expect(tab.hoveredLink?.url.absoluteString == "https://example.test/docs/page")
            // A script link isn't an address to show; nor is nothing.
            controller.pointerMoved(webView, over: FakeHit("javascript:void(0)"), flags: [], userInfo: nil)
            #expect(tab.hoveredLink == nil)
            controller.pointerMoved(webView, over: FakeHit("https://example.test/a"), flags: [], userInfo: nil)
            controller.pointerMoved(webView, over: FakeHit(nil), flags: [], userInfo: nil)
            #expect(tab.hoveredLink == nil)
            controller.pointerMoved(webView, over: nil, flags: [], userInfo: nil)
            #expect(tab.hoveredLink == nil)

            // Leaving the page clears it, and so does the tab going to sleep.
            controller.pointerMoved(webView, over: FakeHit("https://example.test/a"), flags: [], userInfo: nil)
            (webView as? PageView)?.pointerLeft?()
            #expect(tab.hoveredLink == nil)
            controller.pointerMoved(webView, over: FakeHit("https://example.test/a"), flags: [], userInfo: nil)
            #expect(tab.hoveredLink != nil)
            browser.teardown(tab)
            #expect(tab.hoveredLink == nil)
        }

        @Test func theStatusPillShowsTheSiteInFull() {
            let text = LinkStatus.text(for: URL(string: "https://www.github.com/apple/swift")!)
            #expect(String(text.characters) == "github.com/apple/swift")
            let mail = LinkStatus.text(for: URL(string: "mailto:someone@example.test")!)
            #expect(String(mail.characters) == "mailto:someone@example.test")
        }

        /// A note about a page isn't put over the small panel its video floats in.
        @Test func aNoteNeverGoesOverAFloatingVideo() {
            let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 100), configuration: .forTests)
            #expect(Browser.windowForNotes(about: webView) == nil)
            let window = NSWindow(contentRect: webView.frame, styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = webView
            #expect(Browser.windowForNotes(about: webView) === window)
            let panel = FloatPanel(owner: FloatWindow.shared)
            panel.isReleasedWhenClosed = false
            panel.contentView = webView
            #expect(webView.window === panel)
            #expect(Browser.windowForNotes(about: webView) !== panel)
            panel.contentView = nil
            window.close()
            panel.close()
        }

        @Test func aQuestionWaitsForItsAnswer() async throws {
            let browser = Scratch.browser()
            let tab = browser.newTab(URL(string: "about:blank#ask"))
            defer {
                browser.answerQuestion(.unanswered)
                browser.closePeek()
                browser.close(tab)
            }
            // A page asks once it's there: its arrival would drop the question.
            browser.wake(tab)
            try #require(await waitUntil { tab.webView?.url != nil && tab.webView?.isLoading == false })

            // Answered on the card: allowed, remembered.
            async let first = browser.ask(.location, site: "example.test", tab: tab)
            try #require(await waitUntil { browser.pageQuestion != nil })
            #expect(browser.pageQuestion?.tabID == tab.id)
            #expect(browser.pageQuestion?.remembers == true)
            browser.answerQuestion(PageAnswer(allowed: true, remember: true))
            #expect(await first == PageAnswer(allowed: true, remember: true))
            #expect(browser.pageQuestion == nil)

            // Another app is never remembered for the site.
            async let app = browser.ask(.openApp(name: "Mail", app: URL(fileURLWithPath: "/System/Applications/Mail.app")),
                                        site: "example.test", tab: tab)
            try #require(await waitUntil { browser.pageQuestion != nil })
            #expect(browser.pageQuestion?.remembers == false)
            browser.answerQuestion(PageAnswer(allowed: false))
            #expect(await app == PageAnswer(allowed: false))

            // Its page going leaves it unanswered: a no, remembered nowhere.
            async let dropped = browser.ask(.capture(.camera), site: "example.test", tab: tab)
            try #require(await waitUntil { browser.pageQuestion != nil })
            browser.teardown(tab)
            #expect(await dropped == .unanswered)
            #expect(browser.pageQuestion == nil)

            // Choosing another tab does the same.
            let other = browser.newTab(URL(string: "about:blank#other"))
            defer { browser.close(other) }
            browser.select(tab)
            try #require(await waitUntil { tab.webView?.url != nil && tab.webView?.isLoading == false })
            async let left = browser.ask(.capture(.microphone), site: "example.test", tab: tab)
            try #require(await waitUntil { browser.pageQuestion != nil })
            browser.select(other)
            #expect(await left == .unanswered)

            // Opening a peek over the page drops its question so it isn't left behind the dimmed card.
            browser.select(tab)
            try #require(await waitUntil { tab.webView?.url != nil && tab.webView?.isLoading == false })
            async let coveredByPeek = browser.ask(.location, site: "example.test", tab: tab)
            try #require(await waitUntil { browser.pageQuestion != nil })
            browser.peek(URL(string: "about:blank#peek")!, from: tab)
            #expect(await coveredByPeek == .unanswered)
            browser.closePeek()
        }
    }
}
