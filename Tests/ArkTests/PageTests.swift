import AppKit
import Testing
import WebKit
@testable import Ark

extension AllTests {
    /// How pages answer the mouse and the right-click menu, and what a download shows.
    @MainActor @Suite(.serialized) struct PageTests {
        init() { _ = Scratch.folder }

        @Test func linkClicksDoWhatOtherBrowsersDo() {
            // WebKit's buttons are a mask: 1 the main button, 2 the right, 4 the middle.
            #expect(LinkClick(buttons: 1, flags: []) == .plain)
            #expect(LinkClick(buttons: 4, flags: []) == .backgroundTab)
            #expect(LinkClick(buttons: 1, flags: .command) == .backgroundTab)
            #expect(LinkClick(buttons: 1, flags: [.command, .shift]) == .foregroundTab)
            #expect(LinkClick(buttons: 4, flags: .shift) == .foregroundTab)
            #expect(LinkClick(buttons: 1, flags: .option) == .download)
            #expect(LinkClick(buttons: 1, flags: [.command, .option]) == .backgroundTab)
            #expect(LinkClick(buttons: 1, flags: .shift) == .peek)
            // The Enter key on a link, and the right button (which opens the menu instead).
            #expect(LinkClick(buttons: 0, flags: []) == .plain)
            #expect(LinkClick(buttons: 2, flags: []) == .plain)
        }

        @Test func pagesDontGoBackOnBackspace() {
            let page = WebFactory.prepare(WKWebView(frame: .zero, configuration: WKWebViewConfiguration()))
            #expect(page.configuration.preferences.value(forKey: "backspaceKeyNavigationEnabled") as? Bool == false)
        }

        @Test func theMiddleButtonOpensBehindAndShiftInFront() {
            let browser = Scratch.browser()
            let page = browser.newTab(URL(string: "about:blank"))
            browser.openInNewTab(URL(string: "https://example.com/")!, from: page, background: true)
            #expect(browser.selectedTab === page)
            #expect(browser.currentSpace.today.count == 2)
            browser.openInNewTab(URL(string: "https://example.org/")!, from: page, background: false)
            #expect(browser.selectedTab?.url?.host() == "example.org")
        }

        @Test func aDownloadIsAnnouncedThenGoes() async throws {
            let downloads = DownloadManager()
            downloads.lingering = .milliseconds(60)
            let item = DownloadItem(filename: "report.pdf")
            downloads.announce(item)
            #expect(downloads.announced === item)
            // Running: it stays.
            try await Task.sleep(for: .milliseconds(150))
            #expect(downloads.announced === item)
            item.state = .finished
            downloads.ended(item)
            #expect(downloads.announced === item)
            try await Task.sleep(for: .milliseconds(200))
            #expect(downloads.announced == nil)

            // The pointer on the card keeps it until it leaves.
            let next = DownloadItem(filename: "photo.jpg")
            downloads.announce(next)
            downloads.hold(true)
            next.state = .failed
            downloads.ended(next)
            try await Task.sleep(for: .milliseconds(200))
            #expect(downloads.announced === next)
            downloads.hold(false)
            try await Task.sleep(for: .milliseconds(200))
            #expect(downloads.announced == nil)

            // A new one takes over; closing it is immediate.
            downloads.announce(item)
            downloads.announce(next)
            #expect(downloads.announced === next)
            downloads.dismissAnnouncement()
            #expect(downloads.announced == nil)
        }

        @Test func testDownloadsStayInTheTestFolder() {
            #expect(Store.isScratch)
            #expect(Store.downloads.path.hasPrefix(Store.folder.path))
        }
    }
}
