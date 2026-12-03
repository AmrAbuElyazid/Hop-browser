import AppKit
import Testing
import WebKit
@testable import Hop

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
            #expect(LinkClick(buttons: 1, flags: .option) == .split)
            #expect(LinkClick(buttons: 1, flags: [.command, .option]) == .backgroundTab)
            #expect(LinkClick(buttons: 1, flags: .shift) == .peek)
            // The Enter key on a link, and the right button (which opens the menu instead).
            #expect(LinkClick(buttons: 0, flags: []) == .plain)
            #expect(LinkClick(buttons: 2, flags: []) == .plain)
        }

        /// WebKit's link menu, as it comes.
        func webKitMenu(target: AnyObject? = nil, action: Selector? = nil) -> NSMenu {
            let menu = NSMenu()
            for (title, id) in [("Open Link", "WKMenuItemIdentifierOpenLink"),
                                ("Open Link in New Window", "WKMenuItemIdentifierOpenLinkInNewWindow"),
                                ("Download Linked File", "WKMenuItemIdentifierDownloadLinkedFile"),
                                ("", ""),
                                ("Open Image in New Window", "WKMenuItemIdentifierOpenImageInNewWindow"),
                                ("Copy Image", "WKMenuItemIdentifierCopyImage")] {
                if title.isEmpty { menu.addItem(.separator()); continue }
                let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
                item.target = target
                item.identifier = NSUserInterfaceItemIdentifier(id)
                item.tag = id.count
                menu.addItem(item)
            }
            return menu
        }

        @Test func theMenuOffersATabAndAWindow() {
            let menu = webKitMenu()
            PageView.arrange(menu, target: nil, offersPrivate: true)
            #expect(menu.items.map(\.title) == [
                "Open Link", "Open Link in New Tab", "Open Link in Split View", "Open Link in New Window", "Open Link in Private Window",
                "Download Linked File", "", "Open Image in New Tab", "Copy Image",
            ])
            let kinds = menu.items.compactMap { ($0.representedObject as? PageView.Choice)?.kind }
            #expect(kinds == [.backgroundTab, .split, .window, .privateWindow, .backgroundTab])
            // Each still opens through WebKit's own item, for the link it was made for.
            let choice = menu.items[3].representedObject as? PageView.Choice
            #expect(choice?.original.identifier?.rawValue == "WKMenuItemIdentifierOpenLinkInNewWindow")

            // A private window's page has no "Private Window" of its own.
            let privateMenu = webKitMenu()
            PageView.arrange(privateMenu, target: nil, offersPrivate: false)
            #expect(!privateMenu.items.contains { $0.title == "Open Link in Private Window" })
            #expect(privateMenu.items.contains { $0.title == "Open Link in New Window" })
        }

        @Test func thePageMenuOffersThePagesCommands() {
            let menu = NSMenu()
            for (title, id) in [("Back", "WKMenuItemIdentifierGoBack"), ("Reload", "WKMenuItemIdentifierReload"),
                                ("", ""), ("Inspect Element", "WKMenuItemIdentifierInspectElement")] {
                if title.isEmpty { menu.addItem(.separator()); continue }
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.identifier = NSUserInterfaceItemIdentifier(id)
                menu.addItem(item)
            }
            PageView.addPageCommands(to: menu, target: nil)
            #expect(menu.items.map(\.title) == ["Back", "Reload", "", "Save Page As…", "Print…", "Cast…", "Translate to \(PageTranslation.name(of: PageTranslation.target))", "View Page Source", "", "Inspect Element"])
            // A link's menu is the link's: nothing added.
            let link = webKitMenu()
            let before = link.items.map(\.title)
            PageView.addPageCommands(to: link, target: nil)
            #expect(link.items.map(\.title) == before)
        }

        final class WebKitStandIn: NSObject {
            var got: NSMenuItem?
            @objc func forward(_ sender: NSMenuItem) { got = sender }
        }

        @Test func aPickReachesWebKitAndTheWindowItOpens() {
            let webKit = WebKitStandIn()
            let menu = webKitMenu(target: webKit, action: #selector(WebKitStandIn.forward(_:)))
            let page = PageView(frame: .zero, configuration: WKWebViewConfiguration())
            PageView.arrange(menu, target: page, offersPrivate: true)
            let window = menu.items.first { $0.title == "Open Link in New Window" }!
            page.openFromMenu(window)
            // WebKit is handed its own item: what to open comes from it.
            #expect(webKit.got?.identifier?.rawValue == "WKMenuItemIdentifierOpenLinkInNewWindow")
            #expect(page.takeMenuOpen() == .window)
            // Only once: a window the page opens later is the page's own.
            #expect(page.takeMenuOpen() == nil)
        }

        @Test func pagesDontGoBackOnBackspace() {
            let page = WebFactory.prepare(PageView(frame: .zero, configuration: WKWebViewConfiguration()))
            #expect(page.configuration.preferences.value(forKey: "backspaceKeyNavigationEnabled") as? Bool == false)
        }

        @Test func aPeekCoversThePageUnderIt() throws {
            let browser = Scratch.browser()
            let tab = browser.newTab(URL(string: "about:blank"))
            let page = try #require(tab.webView)
            func ignoring() -> Bool? { page.value(forKey: "ignoresMouseMoveEvents") as? Bool }
            #expect(ignoring() == false)
            browser.peek(URL(string: "about:blank#peek")!, from: tab)
            #expect(ignoring() == true)
            browser.closePeek()
            #expect(ignoring() == false)
            // Kept as a tab, it uncovers the page too.
            browser.peek(URL(string: "about:blank#again")!, from: tab)
            browser.keepPeek()
            #expect(ignoring() == false)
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

        @Test func aPDFIsNamedForItsFile() {
            let url = URL(string: "https://example.com/papers/a%20study.pdf")
            #expect(PDFPages.fileName("report.pdf", url: url) == "report.pdf")
            // WebKit names a PDF without the extension as it saves it: with one.
            #expect(PDFPages.fileName("2401.12345v1", url: url) == "2401.12345v1.pdf")
            #expect(PDFPages.fileName(nil, url: url) == "a study.pdf")
            // Only a name, never a path out of where it's saved.
            #expect(PDFPages.fileName("../../secret.pdf", url: url) == "secret.pdf")
            #expect(PDFPages.fileName(nil, url: URL(string: "https://example.com/")) == "download.pdf")
        }

        @Test func aFileHandedOverIsSavedAsADownload() throws {
            let downloads = DownloadManager()
            let data = Data("%PDF-1.4 hop".utf8)
            downloads.save(data, named: "handed.pdf", from: nil)
            downloads.save(data, named: "handed.pdf", from: nil)
            defer { downloads.items.compactMap(\.destination).forEach { try? FileManager.default.removeItem(at: $0) } }
            // Listed like downloads, newest first; the second gets a name of its own.
            #expect(downloads.items.map(\.filename) == ["handed 2.pdf", "handed.pdf"])
            #expect(downloads.items.allSatisfy { $0.state == .finished })
            #expect(downloads.announced === downloads.items.first)
            let first = try #require(downloads.items.last?.destination)
            #expect(try Data(contentsOf: first) == data)
            #expect(first.deletingLastPathComponent().path == Store.downloads.path)
            // Test runs leave macOS's record of downloads alone.
            let quarantine = try first.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
            #expect(quarantine == nil)
        }

        private final class CastLoadWaiter: NSObject, WKNavigationDelegate {
            var expected: WKNavigation?
            var continuation: CheckedContinuation<Void, Never>?
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
                guard expected == nil || navigation === expected else { return }
                continuation?.resume()
                continuation = nil
            }
        }

        @Test func pageCastSelectsLargestAllowedVideoAndDetectsBlockedOrNone() async {
            let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 800), configuration: .forTests)
            let waiter = CastLoadWaiter()
            webView.navigationDelegate = waiter
            func load(_ html: String) async {
                await withCheckedContinuation { continuation in
                    waiter.continuation = continuation
                    waiter.expected = webView.loadHTMLString(html, baseURL: URL(string: "https://example.test/"))
                }
            }

            PageCast.dryRun = true
            defer { PageCast.dryRun = false }

            // Picks largest allowed video, skipping x-webkit-airplay="deny" and disableRemotePlayback.
            await load("""
                <!doctype html><html><body>
                <video id="small" width="160" height="90" src="clip.mp4"></video>
                <video id="big" width="640" height="360" src="clip.mp4"></video>
                <video id="denied" width="800" height="450" src="clip.mp4" x-webkit-airplay="deny"></video>
                <video id="disabled" width="900" height="500" src="clip.mp4" disableRemotePlayback></video>
                </body></html>
                """)
            #expect(await PageCast.run(in: webView) == "would-pick:big")

            // When every sourced video disallows AirPlay, reports "blocked".
            await load("""
                <!doctype html><html><body>
                <video id="denied" width="640" height="360" src="clip.mp4" x-webkit-airplay="deny"></video>
                </body></html>
                """)
            #expect(await PageCast.run(in: webView) == "blocked")

            // No video (or unsourced video) reports "none".
            await load("<!doctype html><html><body><p>Just text</p><video id=\"empty\" width=\"640\" height=\"360\"></video></body></html>")
            #expect(await PageCast.run(in: webView) == "none")

            webView.navigationDelegate = nil
        }
    }
}
