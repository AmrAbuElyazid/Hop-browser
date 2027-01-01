import AppKit
import os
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
                "Open Link in New Tab", "Open Link in Split View", "Open Link in New Window", "Open Link in Private Window",
                "Download Linked File", "", "Open Image in New Tab", "Copy Image",
            ])
            let kinds = menu.items.compactMap { ($0.representedObject as? PageView.Choice)?.kind }
            #expect(kinds == [.backgroundTab, .split, .window, .privateWindow, .backgroundTab])
            // Each still opens through WebKit's own item, for the link it was made for.
            let choice = menu.items[2].representedObject as? PageView.Choice
            #expect(choice?.original.identifier?.rawValue == "WKMenuItemIdentifierOpenLinkInNewWindow")

            // A private window's page has no "Private Window" of its own.
            let privateMenu = webKitMenu()
            PageView.arrange(privateMenu, target: nil, offersPrivate: false)
            #expect(!privateMenu.items.contains { $0.title == "Open Link in Private Window" })
            #expect(privateMenu.items.contains { $0.title == "Open Link in New Window" })
        }

        /// WebKit's menu for selected text, as it comes. Its "Search with
        /// Google" hands the text to macOS, which opens the default browser.
        func selectionMenu() -> NSMenu {
            let menu = NSMenu()
            for (title, id) in [("Look Up “Hop”", "WKMenuItemIdentifierLookUp"),
                                ("Search with Google", "WKMenuItemIdentifierSearchWeb"),
                                ("", ""), ("Copy", "WKMenuItemIdentifierCopy")] {
                if title.isEmpty { menu.addItem(.separator()); continue }
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.identifier = NSUserInterfaceItemIdentifier(id)
                menu.addItem(item)
            }
            return menu
        }

        @Test func aSelectionIsSearchedWithTheEngineInSettings() {
            let page = PageView(frame: .zero, configuration: WKWebViewConfiguration())
            let menu = selectionMenu()
            PageView.arrange(menu, target: page, offersPrivate: true, search: (.duckDuckGo, "Hop browser"))
            #expect(menu.items.map(\.title) == ["Look Up “Hop”", "Search with DuckDuckGo", "", "Copy"])
            let search = menu.items[1]
            #expect(search.identifier?.rawValue != "WKMenuItemIdentifierSearchWeb")
            #expect(search.action == #selector(PageView.searchSelection(_:)))
            #expect(search.target === page)
            #expect(search.representedObject as? String == "Hop browser")

            // Without text the page said was selected, WebKit's item stays as it came.
            for selection in [nil, "", " \n "] {
                let kept = selectionMenu()
                PageView.arrange(kept, target: page, offersPrivate: true, search: (.duckDuckGo, selection))
                #expect(kept.items[1].identifier?.rawValue == "WKMenuItemIdentifierSearchWeb")
            }
            // A link's menu has nothing to search.
            let link = webKitMenu()
            PageView.arrange(link, target: page, offersPrivate: true, search: (.google, "Hop"))
            #expect(!link.items.contains { $0.title.hasPrefix("Search with") })

            // Only what the page said just now is for the menu opening, and only once.
            page.menuSelection = ("just now", .now)
            #expect(page.takeMenuSelection() == "just now")
            #expect(page.takeMenuSelection() == nil)
            page.menuSelection = ("a while ago", .now.addingTimeInterval(-5))
            #expect(page.takeMenuSelection() == nil)
            #expect(page.menuSelection == nil)
        }

        @Test func thePageSaysWhatsSelectedAsTheMenuOpens() async throws {
            let browser = Scratch.browser()
            let tab = browser.newTab(nil)
            let page = try #require(tab.webView as? PageView)
            defer { browser.close(tab) }
            try await PageLoader.load("""
                <p id="text">Hop searches what you pick</p>
                <input id="field" value="a field's words">
                <input id="secret" type="password" value="hunter2 hunter2">
                <iframe id="frame" srcdoc="<p id='inner'>words in a frame</p>"></iframe>
                <p id="long">\(String(repeating: "word ", count: 600))</p>
                """, in: page)
            // A right-click, as far as the page can tell: WebKit has already
            // selected the word under the pointer by the time it's told.
            func rightClick(_ setUp: String) async throws -> String? {
                page.menuSelection = nil
                _ = try await page.callAsyncJavaScript("""
                    \(setUp)
                    document.activeElement.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true }));
                    """, contentWorld: .page)
                _ = await waitUntil(timeout: .seconds(5)) { page.menuSelection != nil }
                return page.menuSelection?.text
            }
            #expect(try await rightClick("getSelection().selectAllChildren(document.getElementById('text'))") == "Hop searches what you pick")
            // A text field's selection, which isn't the page's.
            #expect(try await rightClick("const f = document.getElementById('field'); f.focus(); f.setSelectionRange(2, 7)") == "field")
            // Never a password's.
            #expect(try await rightClick("const s = document.getElementById('secret'); s.focus(); s.select()") == "")
            // In a frame, which has the script too.
            #expect(try await rightClick("""
                document.activeElement.blur();
                const frame = document.getElementById('frame');
                while (!frame.contentDocument?.getElementById('inner')) await new Promise(r => setTimeout(r, 10));
                const inner = frame.contentDocument;
                inner.getSelection().selectAllChildren(inner.getElementById('inner'));
                inner.body.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true }));
                await new Promise(r => setTimeout(r, 50));
                return;
                """) == "words in a frame")
            // Long enough for any search, and no longer.
            let long = try await rightClick("document.activeElement.blur(); getSelection().selectAllChildren(document.getElementById('long'))")
            #expect(long?.count == MenuSelection.longest)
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
            browser.openInNewTab(URL(string: "https://bg.invalid/")!, from: page, background: true)
            #expect(browser.selectedTab === page)
            #expect(browser.currentSpace.today.count == 2)
            browser.openInNewTab(URL(string: "https://fg.invalid/")!, from: page, background: false)
            #expect(browser.selectedTab?.url?.host() == "fg.invalid")
        }

        @Test func aDownloadIsAnnouncedThenGoes() async throws {
            let downloads = DownloadManager()
            downloads.lingering = .milliseconds(40)
            let item = DownloadItem(filename: "report.pdf")
            downloads.announce(item)
            #expect(downloads.announced === item)
            // Running: it stays past the linger interval.
            try await Task.sleep(for: .milliseconds(80))
            #expect(downloads.announced === item)
            item.state = .finished
            downloads.ended(item)
            #expect(downloads.announced === item)
            #expect(await waitUntil { downloads.announced == nil })

            // The pointer on the card keeps it until it leaves.
            let next = DownloadItem(filename: "photo.jpg")
            downloads.announce(next)
            downloads.hold(true)
            next.state = .failed
            downloads.ended(next)
            try await Task.sleep(for: .milliseconds(80))
            #expect(downloads.announced === next)
            downloads.hold(false)
            #expect(await waitUntil { downloads.announced == nil })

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

        /// Closing a tab by hand asks its page first. Only a page with
        /// something to say takes any time, and none can refuse for good.
        @Test func closingAsksThePageButNeverWaitsOnIt() async throws {
            let browser = Scratch.browser()
            func open(_ html: String) async throws -> (BrowserTab, WKWebView) {
                let tab = browser.newTab(nil)
                browser.wake(tab)
                let webView = try #require(tab.webView)
                webView.loadHTMLString(html, baseURL: URL(string: "http://127.0.0.1/"))
                try #require(await waitUntil(timeout: .seconds(10)) { !webView.isLoading && tab.title == "Page" })
                return (tab, webView)
            }
            // Nothing to ask: gone at once.
            let (plain, _) = try await open("<title>Page</title>")
            browser.askToClose(plain)
            #expect(browser.tabs[plain.id] == nil)

            // It listens, but you've done nothing on it: WebKit asks it, not you.
            let listening = "<title>Page</title><script>addEventListener('beforeunload', (e) => { e.preventDefault(); e.returnValue = '' })</script>"
            let (heard, _) = try await open(listening)
            browser.askToClose(heard)
            #expect(await waitUntil(timeout: .seconds(3)) { browser.tabs[heard.id] == nil })

            // However often: what ⇧⌘T brings back is there once.
            let (again, _) = try await open("<title>Page</title>")
            browser.askToClose(again)
            browser.askToClose(again)
            browser.reopenClosed()
            browser.reopenClosed()
            #expect(Set(browser.currentSpace.today).count == browser.currentSpace.today.count)

            // A page that's stuck can't answer, and goes all the same.
            let (stuck, view) = try await open(listening)
            var answered = false
            view.evaluateJavaScript("for (const end = Date.now() + 9000; Date.now() < end;) {}", in: nil, in: .page) { _ in }
            view.evaluateJavaScript("1", in: nil, in: .page) { _ in answered = true }
            try await Task.sleep(for: .milliseconds(500))
            try #require(!answered)
            browser.askToClose(stuck)
            // Not for being asked twice at once, which it may not have heard yet.
            browser.askToClose(stuck)
            #expect(browser.tabs[stuck.id] != nil)
            try await Task.sleep(for: .milliseconds(1100))
            #expect(browser.tabs[stuck.id] != nil)
            browser.askToClose(stuck)
            #expect(browser.tabs[stuck.id] == nil)
        }

        /// A page with something not saved, once you've done something on it:
        /// closing it asks, and you can stay.
        @Test func aPageWithSomethingNotSavedAsksBeforeItsTabCloses() async throws {
            let server = try LinkTestServer(pages: ["/draft.html": """
                <!doctype html><title>Draft</title><style>body { margin: 0 } a { display: block; height: 36px }</style>
                <a id="row" href="#" onclick="return false">something</a>
                <script>addEventListener('beforeunload', (e) => { e.preventDefault(); e.returnValue = '' })</script>
                """, "/slow.html": """
                <!doctype html><title>Slow</title>
                <script>addEventListener('beforeunload', () => { for (const end = Date.now() + 600; Date.now() < end;) {} })</script>
                """])
            defer { server.stop() }
            func draft() async throws -> LinkPage {
                let page = try await LinkPage(#require(URL(string: server.baseURL + "/draft.html")), rows: ["row"], visible: true)
                try await page.click("row")
                _ = try await page.webView.callAsyncJavaScript("await new Promise((done) => setTimeout(done, 100))", contentWorld: .defaultClient)
                return page
            }
            func sheet(_ page: LinkPage) async throws -> NSWindow {
                try #require(await waitUntil(timeout: .seconds(10)) { page.window.attachedSheet != nil })
                return try #require(page.window.attachedSheet)
            }
            let page = try await draft()
            defer { page.close() }
            page.browser.askToClose(page.tab)
            var asking = try await sheet(page)
            // ⌘W again, or for the sheet, leaves the answer to you.
            page.browser.askToClose(page.tab)
            Browser.closeTab(showing: asking)
            #expect(page.browser.tabs[page.tab.id] === page.tab)
            page.window.endSheet(asking, returnCode: .alertSecondButtonReturn)
            try await Task.sleep(for: .milliseconds(300))
            #expect(page.browser.tabs[page.tab.id] === page.tab)
            #expect(page.tab.closing == nil)
            // Staying, then closing again at once: it asks again, however
            // soon after the first.
            for _ in 0..<4 {
                page.browser.askToClose(page.tab)
                asking = try await sheet(page)
                page.window.endSheet(asking, returnCode: .alertSecondButtonReturn)
                try #require(await waitUntil { page.window.attachedSheet == nil && page.tab.closing == nil })
            }
            try await Task.sleep(for: .milliseconds(1100))
            #expect(page.browser.tabs[page.tab.id] === page.tab)

            // Nor for being busy when it's asked: WebKit gives it 50 ms.
            for busy in [200, 900] {
                page.webView.evaluateJavaScript("for (const end = Date.now() + \(busy); Date.now() < end;) {}", in: nil, in: .page) { _ in }
                page.browser.askToClose(page.tab)
                asking = try await sheet(page)
                page.window.endSheet(asking, returnCode: .alertSecondButtonReturn)
                try #require(await waitUntil { page.window.attachedSheet == nil && page.tab.closing == nil })
            }
            #expect(page.browser.tabs[page.tab.id] === page.tab)

            // Pinned beside another, neither unloads while one wants to stay.
            let browser = page.browser, beside = browser.newTab(URL(string: "about:blank#beside"))
            for tab in [page.tab, beside] { browser.move(tab.id, to: .pinnedEnd) }
            browser.select(page.tab)
            page.window.contentView = page.webView
            browser.openInSplit(beside, beside: page.tab, focusIncoming: false)
            let split = try #require(browser.split(containing: beside.id, in: browser.currentSpace))
            browser.askToUnload(split, in: browser.currentSpace)
            asking = try await sheet(page)
            page.window.endSheet(asking, returnCode: .alertSecondButtonReturn)
            try await Task.sleep(for: .milliseconds(300))
            #expect(page.tab.isAwake && beside.isAwake)
            browser.askToUnload(split, in: browser.currentSpace)
            page.window.endSheet(try await sheet(page), returnCode: .alertFirstButtonReturn)
            #expect(await waitUntil(timeout: .seconds(3)) { !page.tab.isAwake && !beside.isAwake })
            #expect(browser.split(containing: beside.id, in: browser.currentSpace) != nil)

            // One that joins the split while another decides is asked as well.
            let joining = try await draft()
            defer { joining.close() }
            let space = joining.browser.currentSpace
            let slow = joining.browser.newTab(URL(string: server.baseURL + "/slow.html"))
            let still = joining.browser.newTab(URL(string: "about:blank#still"))
            for tab in [joining.tab, slow, still] { joining.browser.move(tab.id, to: .pinnedEnd) }
            joining.browser.openInSplit(still, beside: slow, focusIncoming: false)
            let growing = try #require(joining.browser.split(containing: slow.id, in: space))
            let slowView = try #require(slow.webView)
            try #require(await waitUntil(timeout: .seconds(10)) { slowView.url?.path() == "/slow.html" && !slowView.isLoading })
            joining.browser.askToUnload(growing, in: space)
            try #require(slow.closing != nil)
            joining.browser.openInSplit(joining.tab, beside: slow, focusIncoming: true)
            try #require(joining.browser.split(containing: joining.tab.id, in: space)?.id == growing.id)
            joining.window.contentView = joining.webView
            asking = try await sheet(joining)
            #expect(joining.tab.isAwake)
            joining.window.endSheet(asking, returnCode: .alertSecondButtonReturn)
            try #require(await waitUntil { joining.window.attachedSheet == nil && joining.tab.closing == nil })
            #expect(joining.tab.isAwake && slow.isAwake && still.isAwake)

            // Moved to another window while its page decides, it's not this one's to close.
            let moved = try await draft()
            defer { moved.close() }
            moved.browser.askToClose(moved.tab)
            moved.browser.tabs[moved.tab.id] = nil
            moved.browser.close(moved.tab)
            #expect(moved.tab.webView != nil)
            moved.browser.tabs[moved.tab.id] = moved.tab
        }

        /// Tabs that aren't in front take turns, behind whatever is being
        /// asked already, and one that's gone meanwhile isn't brought back.
        @Test func tabsWaitTheirTurnToAskBeforeClosing() async throws {
            let draft = """
                <!doctype html><title>Draft</title><style>body { margin: 0 } a { display: block; height: 36px }</style>
                <a id="row" href="#" onclick="return false">something</a>
                <script>addEventListener('beforeunload', (e) => { e.preventDefault(); e.returnValue = '' })</script>
                """
            let server = try LinkTestServer(pages: ["/draft.html": draft, "/other.html": draft])
            defer { server.stop() }
            let page = try await LinkPage(#require(URL(string: server.baseURL + "/draft.html")), rows: ["row"], visible: true)
            defer { page.close() }
            let browser = page.browser
            // What the window shows, as its pane would.
            let frame = page.webView.frame, content = NSView(frame: frame)
            page.window.contentView = content
            content.addSubview(page.webView)
            func show(_ tab: BrowserTab) {
                for view in content.subviews { view.isHidden = view !== tab.webView }
            }
            func open(_ path: String) async throws -> BrowserTab {
                let tab = browser.newTab(URL(string: server.baseURL + path))
                let view = try #require(tab.webView)
                view.frame = frame
                content.addSubview(view)
                show(tab)
                try #require(await waitUntil(timeout: .seconds(10)) { view.url?.path() == path && !view.isLoading })
                _ = try await view.callAsyncJavaScript("await new Promise((done) => setTimeout(done, 200))", contentWorld: .defaultClient)
                try await page.click("row", on: view)
                _ = try await view.callAsyncJavaScript("await new Promise((done) => setTimeout(done, 100))", contentWorld: .defaultClient)
                return tab
            }
            func sheet() async throws -> NSWindow {
                try #require(await waitUntil(timeout: .seconds(10)) { page.window.attachedSheet != nil })
                return try #require(page.window.attachedSheet)
            }
            try await page.click("row")
            let other = try await open("/other.html"), third = try await open("/other.html")
            browser.select(page.tab)
            show(page.tab)

            browser.askToClose(page.tab)
            let first = try await sheet()
            browser.askToClose(other)
            browser.askToClose(third)
            try await Task.sleep(for: .milliseconds(1300))
            #expect(browser.selectedTab === page.tab)
            #expect(browser.tabs[other.id] === other && browser.tabs[third.id] === third)

            // One moved away while it waits is let be.
            browser.callOffClose(of: other)
            #expect(await waitUntil { !other.askingToLeave && browser.asksToLeave == [page.tab.id, third.id] })
            page.window.endSheet(first, returnCode: .alertSecondButtonReturn)
            #expect(await waitUntil(timeout: .seconds(3)) { browser.selectedTab === third })
            show(third)
            let next = try await sheet()
            #expect(browser.tabs[other.id] === other)
            page.window.endSheet(next, returnCode: .alertFirstButtonReturn)
            #expect(await waitUntil(timeout: .seconds(3)) { browser.tabs[third.id] == nil })
            #expect(browser.asksToLeave.isEmpty)

            // Both of a split, or neither: staying on the second keeps the
            // first, which you'd said could go.
            func answer(_ responses: [NSApplication.ModalResponse]) async throws {
                for (tab, response) in zip([page.tab, other], responses) {
                    #expect(await waitUntil(timeout: .seconds(3)) { tab.askingToLeave && browser.asksToLeave.first == tab.id })
                    show(tab)
                    page.window.endSheet(try await sheet(), returnCode: response)
                    try #require(await waitUntil { page.window.attachedSheet == nil })
                }
                try await Task.sleep(for: .milliseconds(400))
            }
            show(page.tab)
            browser.askToClose([page.tab, other])
            try await answer([.alertFirstButtonReturn, .alertSecondButtonReturn])
            #expect(browser.tabs[page.tab.id] === page.tab && page.tab.isAwake)
            #expect(browser.tabs[other.id] === other && other.isAwake)
            // Pinned, they unload together and stay a split.
            for tab in [page.tab, other] { browser.move(tab.id, to: .pinnedEnd) }
            browser.openInSplit(other, beside: page.tab, focusIncoming: false)
            let split = try #require(browser.split(containing: other.id, in: browser.currentSpace))
            show(page.tab)
            browser.askToUnload(split, in: browser.currentSpace)
            try await answer([.alertFirstButtonReturn, .alertSecondButtonReturn])
            #expect(page.tab.isAwake && other.isAwake)
            #expect(browser.split(containing: other.id, in: browser.currentSpace)?.id == split.id)
            browser.separateSplit(split.id)
            browser.move(page.tab.id, to: .todayStart)

            // So is one put to sleep.
            browser.move(other.id, to: .pinnedEnd)
            browser.select(page.tab)
            show(page.tab)
            browser.askToClose(page.tab)
            let last = try await sheet()
            browser.askToClose(other)
            #expect(await waitUntil { browser.asksToLeave.count == 2 })
            browser.sleep(other)
            page.window.endSheet(last, returnCode: .alertSecondButtonReturn)
            #expect(await waitUntil { browser.asksToLeave.isEmpty })
            #expect(browser.selectedTab === page.tab && !other.isAwake)

            // Called off before the page has answered: nothing comes of it.
            browser.askToClose(page.tab)
            browser.callOffClose(of: page.tab)
            try await Task.sleep(for: .milliseconds(1300))
            #expect(page.window.attachedSheet == nil)
            #expect(browser.tabs[page.tab.id] === page.tab)
            // And it can still be closed, here with another.
            let beside = browser.newTab(URL(string: "about:blank#beside"), select: false)
            browser.askToClose([page.tab, beside])
            page.window.endSheet(try await sheet(), returnCode: .alertFirstButtonReturn)
            #expect(await waitUntil(timeout: .seconds(3)) { browser.tabs[page.tab.id] == nil && browser.tabs[beside.id] == nil })
        }

        /// Archive Tab and Archive Today’s Tabs lose what isn't saved as
        /// closing does, so they ask as it does.
        @Test func archivingByHandAsksFirst() async throws {
            let server = try LinkTestServer(pages: ["/draft.html": """
                <!doctype html><title>Draft</title><style>body { margin: 0 } a { display: block; height: 36px }</style>
                <a id="row" href="#" onclick="return false">something</a>
                <script>addEventListener('beforeunload', (e) => { e.preventDefault(); e.returnValue = '' })</script>
                """])
            defer { server.stop() }
            let page = try await LinkPage(#require(URL(string: server.baseURL + "/draft.html")), rows: ["row"], visible: true)
            defer { page.close() }
            let browser = page.browser, space = browser.currentSpace
            browser.window = page.window
            try await page.click("row")
            _ = try await page.webView.callAsyncJavaScript("await new Promise((done) => setTimeout(done, 100))", contentWorld: .defaultClient)
            /// Answers the question that comes up, once it's the one expected.
            func answer(_ question: String, _ response: NSApplication.ModalResponse) async throws {
                try #require(await waitUntil(timeout: .seconds(10)) { page.window.attachedSheet != nil })
                let sheet = try #require(page.window.attachedSheet)
                #expect(sheet.alphaValue == 0, "a question showed on screen")
                func texts(_ view: NSView) -> [String] {
                    [(view as? NSTextField)?.stringValue].compactMap(\.self) + view.subviews.flatMap(texts)
                }
                #expect(sheet.contentView.map(texts)?.contains(question) == true)
                page.window.endSheet(sheet, returnCode: response)
                try #require(await waitUntil { page.window.attachedSheet !== sheet })
                if response == .alertSecondButtonReturn { try #require(await waitUntil { page.tab.closing == nil }) }
            }
            let archiveAll = "Archive all unpinned tabs in this space?", closePage = "Close this page?"

            browser.askToArchive(page.tab)
            try await answer(closePage, .alertSecondButtonReturn)
            #expect(browser.tabs[page.tab.id] === page.tab && page.tab.isAwake)
            #expect(browser.archive.isEmpty)

            // The rest of Today: one asleep, and one that gets pinned.
            let asleep = browser.newTab(URL(string: "http://127.0.0.1/asleep"), select: false)
            browser.sleep(asleep)
            try #require(!asleep.isAwake)
            let pinned = browser.newTab(URL(string: "http://127.0.0.1/pinned"), select: false)
            let today = space.today
            browser.confirmClearToday()
            try await answer(archiveAll, .alertSecondButtonReturn)
            try await Task.sleep(for: .milliseconds(300))
            #expect(space.today == today && page.window.attachedSheet == nil)
            // Staying on the one page with something to lose keeps them all.
            browser.confirmClearToday()
            try await answer(archiveAll, .alertFirstButtonReturn)
            try await answer(closePage, .alertSecondButtonReturn)
            #expect(space.today == today && browser.archive.isEmpty)
            // One pinned while the page is asked stays.
            browser.confirmClearToday()
            try await answer(archiveAll, .alertFirstButtonReturn)
            try #require(await waitUntil(timeout: .seconds(10)) { page.tab.askingToLeave })
            browser.move(pinned.id, to: .pinnedEnd)
            try await answer(closePage, .alertFirstButtonReturn)
            #expect(await waitUntil(timeout: .seconds(3)) { space.today.isEmpty })
            #expect(browser.tabs[page.tab.id] == nil && browser.tabs[asleep.id] == nil)
            #expect(browser.tabs[pinned.id] === pinned)
            #expect(browser.archive.count == 2)
            // Nothing in Today: nothing to ask.
            browser.confirmClearToday()
            #expect(page.window.attachedSheet == nil)
        }

        /// A page that's stuck, and asked again, goes without its say. Only
        /// that one: another with something not saved still gets to ask.
        @Test func aStuckPageDoesntTakeAnothersDraftWithIt() async throws {
            let draft = """
                <!doctype html><title>Draft</title><style>body { margin: 0 } a { display: block; height: 36px }</style>
                <a id="row" href="#" onclick="return false">something</a>
                <script>addEventListener('beforeunload', (e) => { e.preventDefault(); e.returnValue = '' })</script>
                """
            let server = try LinkTestServer(pages: ["/draft.html": draft])
            defer { server.stop() }
            let page = try await LinkPage(#require(URL(string: server.baseURL + "/draft.html")), rows: ["row"], visible: true)
            defer { page.close() }
            let browser = page.browser
            browser.window = page.window
            try await page.click("row")
            _ = try await page.webView.callAsyncJavaScript("await new Promise((done) => setTimeout(done, 100))", contentWorld: .defaultClient)

            let stuck = browser.newTab(nil, select: false)
            browser.wake(stuck)
            let view = try #require(stuck.webView)
            view.loadHTMLString("<title>Stuck</title><script>addEventListener('beforeunload', (e) => { e.preventDefault() })</script>",
                                baseURL: URL(string: "http://127.0.0.1/"))
            try #require(await waitUntil(timeout: .seconds(10)) { !view.isLoading && stuck.title == "Stuck" })
            view.evaluateJavaScript("for (const end = Date.now() + 9000; Date.now() < end;) {}", in: nil, in: .page) { _ in }
            try await Task.sleep(for: .milliseconds(300))

            browser.askToClose(stuck)
            #expect(stuck.closing != nil)
            try await Task.sleep(for: .milliseconds(1100))
            browser.askToClearToday(browser.currentSpace)
            try #require(await waitUntil(timeout: .seconds(3)) { page.window.attachedSheet != nil })
            #expect(browser.tabs[page.tab.id] === page.tab)
            page.window.endSheet(try #require(page.window.attachedSheet), returnCode: .alertFirstButtonReturn)
            #expect(await waitUntil(timeout: .seconds(3)) { browser.currentSpace.today.isEmpty })
            #expect(browser.archive.contains { $0.title == "Draft" })
        }

        /// Archiving asks a peek over the tab, which would go with it, and a
        /// tab woken while a slow page was deciding. One closed and reopened
        /// meanwhile stays.
        @Test func archivingLosesNothingOpenedMeanwhile() async throws {
            let draft = """
                <!doctype html><title>Draft</title><style>body { margin: 0 } a { display: block; height: 36px }</style>
                <a id="row" href="#" onclick="return false">something</a>
                <script>addEventListener('beforeunload', (e) => { e.preventDefault(); e.returnValue = '' })</script>
                """
            let server = try LinkTestServer(pages: ["/draft.html": draft, "/other.html": draft, "/plain.html": "<title>Plain</title>"])
            defer { server.stop() }
            let page = try await LinkPage(#require(URL(string: server.baseURL + "/plain.html")), rows: ["row"], visible: true)
            defer { page.close() }
            let browser = page.browser, space = browser.currentSpace, frame = page.webView.frame
            browser.window = page.window
            /// Shows a tab's page in the window and does something on it.
            func edit(_ tab: BrowserTab) async throws {
                let view = try #require(tab.webView)
                view.frame = frame
                page.window.contentView = view
                try #require(await waitUntil(timeout: .seconds(10)) { tab.title == "Draft" && view.url != nil && !view.isLoading })
                _ = try await view.callAsyncJavaScript("await new Promise((done) => setTimeout(done, 200))", contentWorld: .defaultClient)
                try await page.click("row", on: view)
                _ = try await view.callAsyncJavaScript("await new Promise((done) => setTimeout(done, 100))", contentWorld: .defaultClient)
            }
            func stay() async throws {
                try #require(await waitUntil(timeout: .seconds(10)) { page.window.attachedSheet != nil })
                page.window.endSheet(try #require(page.window.attachedSheet), returnCode: .alertSecondButtonReturn)
                try #require(await waitUntil { page.window.attachedSheet == nil && browser.allPages.allSatisfy { $0.closing == nil } })
            }

            // A peek with something not saved, over a tab with nothing to say.
            browser.peek(try #require(URL(string: server.baseURL + "/draft.html")), from: page.tab)
            let peek = try #require(browser.peek)
            try await edit(peek)
            browser.askToArchive(page.tab)
            try await stay()
            browser.askToClearToday(space)
            try await stay()
            #expect(browser.peek === peek && peek.isAwake)
            #expect(browser.tabs[page.tab.id] === page.tab && browser.archive.isEmpty)
            browser.closePeek()

            // A page that's stuck (of another site, or it would hold up the
            // others' too), under a tab asleep and one to close and reopen.
            let stuck = browser.newTab(nil, select: false)
            browser.wake(stuck)
            let view = try #require(stuck.webView)
            view.loadHTMLString("<title>Stuck</title><script>addEventListener('beforeunload', (e) => { e.preventDefault() })</script>",
                                baseURL: URL(string: "http://stuck.example/"))
            let asleep = browser.newTab(URL(string: server.baseURL + "/other.html"), select: false)
            let reopened = browser.newTab(URL(string: server.baseURL + "/plain.html"), select: false)
            try #require(await waitUntil(timeout: .seconds(10)) {
                stuck.title == "Stuck" && asleep.title == "Draft" && !view.isLoading && asleep.webView?.isLoading == false
            })
            browser.sleep(asleep)
            view.evaluateJavaScript("for (const end = Date.now() + 9000; Date.now() < end;) {}", in: nil, in: .page) { _ in }
            try await Task.sleep(for: .milliseconds(300))
            browser.askToClearToday(space)
            #expect(stuck.closing != nil)
            browser.close(reopened)
            browser.reopenClosed()
            let again = try #require(browser.tabs[reopened.id])
            #expect(again !== reopened)
            browser.select(asleep)
            try await edit(asleep)
            #expect(stuck.closing != nil)
            // The one woken gets its say, and Stay keeps them all.
            try await stay()
            #expect(browser.tabs[asleep.id] === asleep && browser.tabs[stuck.id] === stuck)
            #expect(browser.archive.isEmpty)
            // The one reopened isn't the one asked about.
            browser.clearToday([reopened], in: space)
            #expect(browser.tabs[reopened.id] === again && space.today.contains(again.id))
        }

        /// ⌘W closes a tab whose page has a dialog up, and the dialog always
        /// goes with its tab.
        @Test func aPagesDialogGoesWithItsTab() async throws {
            let server = try LinkTestServer(pages: ["/": "<!doctype html><title>Page</title><a id=row href='#'>row</a>"])
            let guarded = try LiveTestHTTPServer(routes: ["/": (401, "text/plain", Data("no".utf8), 0)],
                                                 headers: ["/": ["WWW-Authenticate": "Basic realm=\"test\""]])
            defer {
                server.stop()
                guarded.stop()
            }
            for signIn in [false, true] {
                for byKey in [true, false] {
                    let page = try await LinkPage(#require(URL(string: server.baseURL + "/")), rows: ["row"], visible: true)
                    defer { page.close() }
                    if signIn {
                        page.browser.load(try #require(URL(string: guarded.baseURL + "/")), in: page.tab)
                    } else {
                        _ = try await page.webView.evaluateJavaScript("setTimeout(() => { for (;;) alert('again') }, 0); 1")
                    }
                    try #require(await waitUntil(timeout: .seconds(5)) { page.window.attachedSheet != nil })
                    let dialog = try #require(page.window.attachedSheet)
                    // Another tab may be the one selected: a pane beside it, say.
                    page.browser.currentSpace.selectedTabID = nil
                    if byKey { Browser.closeTab(showing: dialog) } else { page.browser.close(page.tab) }
                    #expect(page.browser.tabs[page.tab.id] == nil, "sign in \(signIn), key \(byKey)")
                    #expect(await waitUntil(timeout: .seconds(3)) { page.window.attachedSheet == nil }, "sign in \(signIn), key \(byKey)")
                }
            }
        }

        /// When you go back to a tab whose page died, the page loads again,
        /// once, whether or not WebKit said that it died.
        @Test(arguments: [true, false])
        func aPageThatDiedLoadsAgainWhenYouGoBack(isTold: Bool) async throws {
            let loads = OSAllocatedUnfairLock(initialState: 0)
            let http = try LiveTestHTTPServer(
                routes: ["/": (200, "text/html", Data("<title>Page</title>".utf8), 0)],
                onRequest: { path in if path == "/" { loads.withLock { $0 += 1 } } })
            let browser = Scratch.browser()
            defer {
                for tab in Array(browser.tabs.values) { browser.close(tab) }
                http.stop()
            }
            let tab = browser.newTab(URL(string: http.baseURL + "/"))
            let webView = try #require(tab.webView)
            try #require(await waitUntil(timeout: .seconds(10)) { webView.title == "Page" && !tab.isLoading })
            browser.newTab(.blank)
            let process = try #require(WebProcess.id(of: webView))
            try #require(Stuck.isWebContentProcess(process))
            if !isTold { webView.navigationDelegate = nil }
            #expect(kill(process, SIGKILL) == 0)

            browser.select(tab)
            #expect(await waitUntil(timeout: .seconds(10)) {
                webView.title == "Page" && !webView.isLoading
                    && WebProcess.id(of: webView).map { $0 != process } == true
            })
            #expect(loads.withLock { $0 } == 2)
        }

        /// A window a peeked page opens, to sign in say, can report back to
        /// it: the peek becomes a tab. A plain link to a new tab needs none.
        @Test func aWindowOpenedFromAPeekKeepsItsOpener() async throws {
            let browser = Scratch.browser()
            let under = browser.newTab(URL(string: "about:blank#under"))
            defer {
                browser.closePeek()
                for tab in Array(browser.tabs.values) { browser.close(tab) }
            }
            func peek() async throws -> (BrowserTab, WKWebView) {
                browser.select(under)
                browser.peek(try #require(URL(string: "about:blank#peek")), from: under)
                let tab = try #require(browser.peek), page = try #require(tab.webView)
                try #require(await waitUntil(timeout: .seconds(10)) { page.url != nil && !page.isLoading })
                page.loadHTMLString("<title>Peeked</title><a target=_blank href='about:blank#link'>link</a>", baseURL: URL(string: "http://127.0.0.1/"))
                try #require(await waitUntil(timeout: .seconds(10)) { !page.isLoading && tab.title == "Peeked" })
                return (tab, page)
            }

            let (opener, page) = try await peek()
            _ = try await page.evaluateJavaScript("addEventListener('message', (e) => document.title = e.data); !!window.open('about:blank#popup')")
            #expect(await waitUntil { browser.selectedTab !== under })
            let popup = try #require(browser.selectedTab)
            #expect(browser.peek == nil)
            #expect(browser.tabs[opener.id] === opener)
            #expect(opener.webView === page)
            _ = try await popup.webView?.evaluateJavaScript("opener.postMessage('signed in', '*')")
            #expect(await waitUntil { opener.title == "signed in" })
            browser.close(popup)
            #expect(browser.selectedTab === opener)

            // No opener to go back to: the peek closes, as for a link in a tab.
            let (gone, second) = try await peek()
            _ = try await second.evaluateJavaScript("document.querySelector('a').click()")
            #expect(await waitUntil { browser.selectedTab !== under && browser.peek == nil })
            #expect(browser.tabs[gone.id] == nil)
            #expect(await waitUntil { gone.webView == nil })
        }

        @Test func aPDFWithALongNameOpensInPreview() throws {
            // ".pdf" made it too long to write, and nothing opened.
            var opened: [URL] = []
            PDFPreviewFiles.debugOpenHook = { opened.append($0) }
            defer {
                PDFPreviewFiles.debugOpenHook = nil
                PDFPreviewFiles.folder.cleanUp()
            }
            let data = Data("%PDF-1.4 hop".utf8)
            for name in [String(repeating: "a", count: 255), String(repeating: "ع", count: 127), String(repeating: "b", count: 300) + ".pdf"] {
                let url = try #require(PDFPreviewFiles.open(data, named: name))
                #expect(try Data(contentsOf: url) == data)
                #expect(url.pathExtension == "pdf")
                #expect(opened.last == url)
            }
        }

        @Test func aFileHandedOverIsSavedAsADownload() async throws {
            let downloads = DownloadManager()
            let data = Data("%PDF-1.4 hop".utf8)
            downloads.save(data, named: "handed.pdf", from: nil)
            downloads.save(data, named: "handed.pdf", from: nil)
            defer { downloads.items.compactMap(\.destination).forEach { try? FileManager.default.removeItem(at: $0) } }
            // Listed like downloads, newest first; the second gets a name of its own.
            #expect(downloads.items.map(\.filename) == ["handed 2.pdf", "handed.pdf"])
            #expect(await waitUntil { downloads.items.allSatisfy { $0.state == .finished } })
            #expect(downloads.announced === downloads.items.first)
            let first = try #require(downloads.items.last?.destination)
            #expect(try Data(contentsOf: first) == data)
            #expect(first.deletingLastPathComponent().path == Store.downloads.path)
            // Test runs leave macOS's record of downloads alone.
            let quarantine = try first.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
            #expect(quarantine == nil)
        }

        @Test func theDownloadLocationIsKeptAndReadBack() throws {
            var settings = AppSettings()
            #expect(settings.downloadLocation == .downloads)
            #expect(settings.downloadFolder == nil)
            settings.downloadLocation = .folder
            settings.downloadFolder = "/Volumes/Archive/Inbox"
            let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
            #expect(decoded.downloadLocation == .folder)
            #expect(decoded.downloadFolder == "/Volumes/Archive/Inbox")
            // A choice this version doesn't know keeps files in Downloads, and a folder is a whole path.
            let unknown = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"downloadLocation":"cloud","downloadFolder":"Inbox"}"#.utf8))
            #expect(unknown.downloadLocation == .downloads)
            #expect(unknown.downloadFolder == nil)
        }

        @Test func filesGoToTheFolderPickedWhileItsThere() async throws {
            let downloads = DownloadManager()
            let picked = Store.folder.appendingPathComponent("Picked \(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: picked, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.removeItem(at: picked)
                downloads.items.compactMap(\.destination).forEach { try? FileManager.default.removeItem(at: $0) }
            }
            let data = Data("%PDF-1.4 hop".utf8)

            // Picked, but Downloads still chosen: the folder waits in the menu.
            var settings = AppSettings()
            settings.downloadFolder = picked.path
            downloads.follow(settings)
            #expect(downloads.folder == Store.downloads)

            settings.downloadLocation = .folder
            downloads.follow(settings)
            #expect(downloads.folder.path == picked.path)
            downloads.save(data, named: "picked.pdf", from: nil)
            #expect(downloads.items.first?.destination?.deletingLastPathComponent().path == picked.path)
            #expect(await waitUntil { downloads.items.first?.state == .finished })

            // Gone, like a drive unplugged: Downloads until it's back.
            try FileManager.default.removeItem(at: picked)
            #expect(downloads.folder == Store.downloads)
            downloads.save(data, named: "picked.pdf", from: nil)
            #expect(downloads.items.first?.destination?.deletingLastPathComponent().path == Store.downloads.path)
            #expect(await waitUntil { !downloads.isBusy })
        }

        @Test func askingSavesAFileHandedOverWhereThePanelSays() async throws {
            let downloads = DownloadManager()
            let picked = Store.folder.appendingPathComponent("Picked \(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: picked, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: picked) }
            var settings = AppSettings()
            settings.downloadLocation = .ask
            downloads.follow(settings)
            var asked: [(name: String, folder: URL)] = []
            var answer: URL?
            downloads.choose = { name, folder, _ in
                asked.append((name, folder))
                return answer
            }
            let data = Data("%PDF-1.4 hop".utf8)

            // Cancelled: nothing written, nothing listed. The panel starts in Downloads.
            downloads.save(data, named: "a:b.pdf", from: nil)
            #expect(await waitUntil { asked.count == 1 })
            #expect(asked.first?.name == "a-b.pdf")
            #expect(asked.first?.folder == Store.downloads)

            // Saved over a file the panel asked to replace (Trash, outside test runs).
            let existing = picked.appendingPathComponent("mine.pdf")
            try Data("old".utf8).write(to: existing)
            answer = existing
            downloads.save(data, named: "handed.pdf", from: nil)
            #expect(await waitUntil { downloads.items.count == 1 })
            #expect(await waitUntil { downloads.items.first?.state == .finished })
            #expect(downloads.items.map(\.filename) == ["mine.pdf"])
            #expect(try Data(contentsOf: existing) == data)

            // A "/" typed in the panel is a ":" in the name: not the file with a "-".
            let other = picked.appendingPathComponent("2026-04.pdf")
            try Data("keep".utf8).write(to: other)
            answer = picked.appendingPathComponent("2026:04.pdf")
            downloads.save(data, named: "handed.pdf", from: nil)
            #expect(await waitUntil { downloads.items.count == 2 })
            #expect(downloads.items.first?.filename == "2026:04.pdf")
            #expect(try Data(contentsOf: other) == Data("keep".utf8))

            // The panel opens next where it last saved.
            answer = nil
            downloads.save(data, named: "again.pdf", from: nil)
            #expect(await waitUntil { asked.count == 4 })
            #expect(asked.last?.folder.path == picked.path)
        }

        @Test func aDownloadThatFailsBeforeAskingIsListed() async throws {
            let browser = Scratch.browser()
            let tab = browser.newTab(nil)
            let webView = try #require(tab.webView)
            defer { browser.close(tab) }
            browser.settings.downloadLocation = .ask
            // The page's script stands in for your click.
            browser.updateSite("127.0.0.1") { $0.downloads = true }
            var asked = 0
            browser.downloads.choose = { _, _, _ in
                asked += 1
                return nil
            }
            // A link to save from a server that's gone: it fails before there's
            // a file to ask about. (Same origin, so the link's download holds.)
            let origin = "http://127.0.0.1:\(try closedPort())"
            webView.loadHTMLString("<a download href=\"/gone.bin\">Get</a><script>document.querySelector('a').click()</script>",
                                   baseURL: URL(string: origin + "/"))
            #expect(await waitUntil(timeout: .seconds(10)) { browser.downloads.items.first?.state == .failed })
            #expect(asked == 0)
            #expect(browser.downloads.announced === browser.downloads.items.first)
            #expect(!browser.downloads.isDownloading(in: webView))
        }

        @Test func aDownloadGoesWhereSettingsSay() async throws {
            let files = ["/picked.bin", "/cancelled.bin", "/renamed.bin"]
            let http = try LiveTestHTTPServer(
                routes: Dictionary(uniqueKeysWithValues: files.map { ($0, (200, "application/octet-stream", Data($0.utf8), 0)) }),
                headers: Dictionary(uniqueKeysWithValues: files.map { ($0, ["Content-Disposition": "attachment; filename=\"\($0.dropFirst())\""]) }))
            defer { http.stop() }
            let browser = Scratch.browser()
            let tab = browser.newTab(nil)
            let webView = try #require(tab.webView)
            let picked = Store.folder.appendingPathComponent("Picked \(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: picked, withIntermediateDirectories: true)
            defer {
                browser.close(tab)
                try? FileManager.default.removeItem(at: picked)
            }
            func load(_ path: String) { webView.load(URLRequest(url: URL(string: http.baseURL + path)!)) }

            // A folder picked with Other…
            browser.settings.downloadFolder = picked.path
            browser.settings.downloadLocation = .folder
            load("/picked.bin")
            #expect(await waitUntil(timeout: .seconds(10)) { browser.downloads.items.first?.state == .finished })
            #expect(browser.downloads.items.first?.destination?.path == picked.appendingPathComponent("picked.bin").path)

            // Asked: listed once a place is picked, and the tab keeps its page meanwhile.
            browser.settings.downloadLocation = .ask
            var names: [String] = []
            var pending: CheckedContinuation<URL?, Never>?
            browser.downloads.choose = { name, _, _ in
                names.append(name)
                return await withCheckedContinuation { pending = $0 }
            }
            load("/cancelled.bin")
            #expect(await waitUntil(timeout: .seconds(10)) { pending != nil })
            #expect(names == ["cancelled.bin"])
            #expect(browser.downloads.items.count == 1)
            #expect(browser.downloads.isDownloading(in: webView))
            // Cancel stops it, and it's never listed.
            pending?.resume(returning: nil)
            pending = nil
            #expect(await waitUntil(timeout: .seconds(5)) { !browser.downloads.isDownloading(in: webView) })
            #expect(browser.downloads.items.count == 1)
            #expect(browser.downloads.announced?.filename != "cancelled.bin")

            load("/renamed.bin")
            #expect(await waitUntil(timeout: .seconds(10)) { pending != nil })
            #expect(browser.downloads.items.count == 1)
            let chosen = picked.appendingPathComponent("chosen name.bin")
            pending?.resume(returning: chosen)
            pending = nil
            #expect(await waitUntil(timeout: .seconds(10)) {
                browser.downloads.items.count == 2 && browser.downloads.items.first?.state == .finished
            })
            #expect(browser.downloads.items.first?.filename == "chosen name.bin")
            #expect(browser.downloads.announced === browser.downloads.items.first)
            #expect(try Data(contentsOf: chosen) == Data("/renamed.bin".utf8))
            #expect(!FileManager.default.fileExists(atPath: Store.downloads.appendingPathComponent("cancelled.bin").path))
        }

        @Test func aDownloadNamedTooLongToSaveIsShortened() async throws {
            // Exports are named for the document, so a long title, in any
            // script, made a name the disk refused and the download failed.
            let arabic = String(repeating: "ع", count: 300) + ".csv"
            let longest = String(repeating: "b", count: 251) + ".csv"
            let encoded = arabic.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: ".csv")) ?? arabic
            let http = try LiveTestHTTPServer(routes: [
                "/ascii.csv": (200, "text/csv", Data("a,b\n".utf8), 0),
                "/arabic.csv": (200, "text/csv", Data("a,b\n".utf8), 0),
                "/longest.csv": (200, "text/csv", Data("a,b\n".utf8), 0),
            ], headers: [
                "/ascii.csv": ["Content-Disposition": "attachment; filename=\"\(String(repeating: "a", count: 300)).csv\""],
                "/arabic.csv": ["Content-Disposition": "attachment; filename*=UTF-8''\(encoded)"],
                "/longest.csv": ["Content-Disposition": "attachment; filename=\"\(longest)\""],
            ])
            defer { http.stop() }
            let browser = Scratch.browser()
            let tab = browser.newTab(nil)
            let webView = try #require(tab.webView)
            defer {
                browser.close(tab)
                browser.downloads.items.compactMap(\.destination).forEach { try? FileManager.default.removeItem(at: $0) }
            }
            var expected: [String] = []
            func download(_ path: String, as name: String) async {
                expected.insert(name, at: 0)
                webView.load(URLRequest(url: URL(string: http.baseURL + path)!))
                #expect(await waitUntil(timeout: .seconds(10)) {
                    browser.downloads.items.count == expected.count && browser.downloads.items.first?.state != .running
                }, "\(path)")
            }
            await download("/ascii.csv", as: String(repeating: "a", count: 251) + ".csv")
            await download("/arabic.csv", as: String(repeating: "ع", count: 125) + ".csv")
            // It fits, but its copy needs room for the number.
            await download("/longest.csv", as: longest)
            await download("/longest.csv", as: String(repeating: "b", count: 249) + " 2.csv")
            #expect(browser.downloads.items.map(\.filename) == expected)
            #expect(browser.downloads.items.allSatisfy { $0.state == .finished })

            // A file handed over whole, from a PDF's bar, is named the same way.
            browser.downloads.save(Data("%PDF-1.4 hop".utf8), named: String(repeating: "p", count: 300) + ".pdf", from: nil)
            #expect(browser.downloads.items.first?.filename == String(repeating: "p", count: 251) + ".pdf")
            #expect(await waitUntil { browser.downloads.items.first?.state == .finished })
        }

        @Test func aDownloadIsNeverSavedAsAHiddenFile() async throws {
            // macOS drops the dot from ".zshenv", but not with a space before
            // it. In the home folder, zsh would run that file.
            let http = try LiveTestHTTPServer(routes: [
                "/space": (200, "application/octet-stream", Data("true\n".utf8), 0),
                "/zero-width": (200, "application/octet-stream", Data("true\n".utf8), 0),
                "/mark": (200, "application/octet-stream", Data("true\n".utf8), 0),
            ], headers: [
                "/space": ["Content-Disposition": "attachment; filename=\" .zshenv\""],
                "/zero-width": ["Content-Disposition": "attachment; filename*=UTF-8''%E2%80%8B.zprofile"],
                "/mark": ["Content-Disposition": "attachment; filename*=UTF-8''%20%EF%BB%BF.zlogin"],
            ])
            defer { http.stop() }
            let browser = Scratch.browser()
            let tab = browser.newTab(nil)
            let webView = try #require(tab.webView)
            let picked = Store.folder.appendingPathComponent("Picked \(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: picked, withIntermediateDirectories: true)
            defer {
                browser.close(tab)
                try? FileManager.default.removeItem(at: picked)
            }
            browser.settings.downloadLocation = .folder
            browser.settings.downloadFolder = picked.path
            func saved(_ path: String, _ count: Int) async {
                webView.load(URLRequest(url: URL(string: http.baseURL + path)!))
                #expect(await waitUntil(timeout: .seconds(10)) {
                    browser.downloads.items.count == count && browser.downloads.items.first?.state == .finished
                }, "\(path)")
            }
            await saved("/space", 1)
            await saved("/zero-width", 2)
            await saved("/mark", 3)
            #expect(try FileManager.default.contentsOfDirectory(atPath: picked.path).sorted() == ["zlogin", "zprofile", "zshenv"])

            // The save panel offers the same name, and saving it as offered keeps it.
            let asked = picked.appendingPathComponent("Asked", isDirectory: true)
            try FileManager.default.createDirectory(at: asked, withIntermediateDirectories: true)
            browser.settings.downloadLocation = .ask
            browser.downloads.choose = { name, _, _ in asked.appendingPathComponent(name) }
            await saved("/mark", 4)
            #expect(try FileManager.default.contentsOfDirectory(atPath: asked.path) == ["zlogin"])
        }

        @Test func aDownloadShowsTheExtensionItHas() async throws {
            // Both read as PDFs in the download card, and are scripts.
            let http = try LiveTestHTTPServer(routes: [
                "/turned": (200, "application/octet-stream", Data("true\n".utf8), 0),
                "/broken": (200, "application/octet-stream", Data("true\n".utf8), 0),
            ], headers: [
                "/turned": ["Content-Disposition": "attachment; filename*=UTF-8''invoice%E2%80%AEfdp.command"],
                "/broken": ["Content-Disposition": "attachment; filename*=UTF-8''report.pdf%E2%80%A8.command"],
            ])
            defer { http.stop() }
            let browser = Scratch.browser()
            let tab = browser.newTab(nil)
            let webView = try #require(tab.webView)
            defer {
                browser.close(tab)
                browser.downloads.items.compactMap(\.destination).forEach { try? FileManager.default.removeItem(at: $0) }
            }
            for (n, path) in ["/turned", "/broken"].enumerated() {
                webView.load(URLRequest(url: URL(string: http.baseURL + path)!))
                #expect(await waitUntil(timeout: .seconds(10)) {
                    browser.downloads.items.count == n + 1 && browser.downloads.items.first?.state == .finished
                }, "\(path)")
            }
            #expect(browser.downloads.items.map(\.filename) == ["report.pdf .command", "invoicefdp.command"])
            #expect(browser.downloads.items.allSatisfy { FileManager.default.fileExists(atPath: $0.destination?.path ?? "") })

            // One that fails before the server names it is listed by its
            // address, which can be made to read the same way. (The page's
            // script stands in for your click.)
            browser.updateSite("127.0.0.1") { $0.downloads = true }
            let origin = "http://127.0.0.1:\(try closedPort())"
            webView.loadHTMLString("<a download href=\"/report.pdf%E2%80%A8.command\">Get</a><script>document.querySelector('a').click()</script>",
                                   baseURL: URL(string: origin + "/"))
            #expect(await waitUntil(timeout: .seconds(10)) { browser.downloads.items.first?.state == .failed })
            #expect(browser.downloads.items.first?.filename == "report.pdf .command")
        }

        @Test func aFileSentToBeSavedIsSavedFromAFrameToo() async throws {
            // Sites export through a hidden frame, loaded directly or by posting
            // a form into it, as Google Sheets and Docs do. A CSV or PDF sent
            // there to be saved was shown in the frame, out of sight.
            let http = try LiveTestHTTPServer(routes: [
                "/shown.csv": (200, "text/csv", Data("a,b\n".utf8), 0),
                "/report.csv": (200, "text/csv", Data("a,b\n1,2\n".utf8), 0),
                "/report.pdf": (200, "application/pdf", Data("%PDF-1.4 hop".utf8), 0),
                "/posted.csv": (200, "text/csv", Data("c,d\n".utf8), 0),
            ], headers: [
                "/report.csv": ["Content-Disposition": "attachment; filename=\"report.csv\""],
                "/report.pdf": ["Content-Disposition": "Attachment; filename=report.pdf"],
                "/posted.csv": ["Content-Disposition": "attachment; filename=\"posted.csv\""],
            ])
            defer { http.stop() }
            let browser = Scratch.browser()
            // The tab's own web view, so the policy runs through Hop's wiring.
            let tab = browser.newTab(nil)
            let webView = try #require(tab.webView)
            defer {
                browser.close(tab)
                browser.downloads.items.compactMap(\.destination).forEach { try? FileManager.default.removeItem(at: $0) }
            }

            // The page's script stands in for your click.
            browser.updateSite("127.0.0.1") { $0.downloads = true }
            let frames = ["/shown.csv", "/report.csv", "/report.pdf"].map { "<iframe hidden src=\"\($0)\"></iframe>" }
            let form = "<iframe hidden name=\"sink\"></iframe><form method=\"post\" action=\"/posted.csv\" target=\"sink\"></form><script>document.forms[0].submit()</script>"
            webView.loadHTMLString(frames.joined() + form, baseURL: URL(string: http.baseURL)!)
            let deadline = ContinuousClock.now + .seconds(15)
            while browser.downloads.items.filter({ $0.state == .finished }).count < 3, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }

            // Only what was sent to be saved: a frame's CSV without the header still shows.
            var shown: String?
            while shown != "text/csv", ContinuousClock.now < deadline {
                shown = try? await webView.evaluateJavaScript("document.querySelector('iframe').contentDocument.contentType") as? String
                if shown != "text/csv" { try await Task.sleep(for: .milliseconds(50)) }
            }
            #expect(shown == "text/csv")
            #expect(Set(browser.downloads.items.map { "\($0.filename) \($0.state)" }) == ["report.csv finished", "report.pdf finished", "posted.csv finished"])
        }

        @Test func pageCastSelectsLargestAllowedVideoAndDetectsBlockedOrNone() async throws {
            let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 800), configuration: .forTests)

            PageCast.dryRun = true
            defer { PageCast.dryRun = false }

            // Picks largest allowed video, skipping x-webkit-airplay="deny" and disableRemotePlayback.
            try await PageLoader.load("""
                <!doctype html><html><body>
                <video id="small" width="160" height="90" src="clip.mp4"></video>
                <video id="big" width="640" height="360" src="clip.mp4"></video>
                <video id="denied" width="800" height="450" src="clip.mp4" x-webkit-airplay="deny"></video>
                <video id="disabled" width="900" height="500" src="clip.mp4" disableRemotePlayback></video>
                </body></html>
                """, in: webView)
            #expect(await PageCast.run(in: webView) == "would-pick:big")

            // When every sourced video disallows AirPlay, reports "blocked".
            try await PageLoader.load("""
                <!doctype html><html><body>
                <video id="denied" width="640" height="360" src="clip.mp4" x-webkit-airplay="deny"></video>
                </body></html>
                """, in: webView)
            #expect(await PageCast.run(in: webView) == "blocked")

            // No video (or unsourced video) reports "none".
            try await PageLoader.load("<!doctype html><html><body><p>Just text</p><video id=\"empty\" width=\"640\" height=\"360\"></video></body></html>", in: webView)
            #expect(await PageCast.run(in: webView) == "none")
        }

        /// A loopback port nothing listens on: free a moment ago, and closed
        /// before this returns (a test server's closes later, on its queue).
        private func closedPort() throws -> UInt16 {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw POSIXError(.EBADF) }
            defer { Darwin.close(fd) }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let found = withUnsafeMutablePointer(to: &addr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
                }
            }
            guard found else { throw POSIXError(.EADDRNOTAVAIL) }
            return UInt16(bigEndian: addr.sin_port)
        }

        private func waitUntil(timeout: Duration = .seconds(1), _ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while !condition() {
                if ContinuousClock.now >= deadline { return false }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return true
        }

        @Test func transientZoomGuardWaitsForSettleAndPresentationFlush() async throws {
            var pendingFlushes: [@MainActor () -> Void] = []
            let zoomGuard = TransientZoomGuard { done in
                pendingFlushes.append(done)
            }
            zoomGuard.pinchSettleDelay = .milliseconds(40)
            zoomGuard.flushTimeout = .seconds(1)

            // Idle: no delay and no presentation flush.
            #expect(!zoomGuard.isPendingForTesting)
            await zoomGuard.waitIfNeeded()
            #expect(pendingFlushes.isEmpty)

            // Pinch ended: waits through settle delay and the async presentation flush.
            zoomGuard.notePinchEnded()
            #expect(zoomGuard.isPendingForTesting)
            var waiterDone = false
            let waiter = Task { @MainActor in
                await zoomGuard.waitIfNeeded()
                waiterDone = true
            }
            try #require(await waitUntil { pendingFlushes.count == 1 })
            #expect(!waiterDone)

            pendingFlushes.removeFirst()()
            await waiter.value
            #expect(waiterDone)
            #expect(!zoomGuard.isPendingForTesting)

            // Settled: subsequent navigations don't flush again.
            await zoomGuard.waitIfNeeded()
            #expect(pendingFlushes.isEmpty)

            // Synchronous flush callback (e.g. blank webView without a running process).
            var syncCount = 0
            let syncGuard = TransientZoomGuard { done in
                syncCount += 1
                done()
            }
            syncGuard.pinchSettleDelay = .milliseconds(30)
            syncGuard.notePinchEnded()
            await syncGuard.waitIfNeeded()
            #expect(syncCount == 1)
            #expect(!syncGuard.isPendingForTesting)
        }

        @Test func transientZoomGuardSmartZoomRunsTwoPassesEvenWhenFirstFlushIsLate() async throws {
            var pendingFlushes: [@MainActor () -> Void] = []
            let zoomGuard = TransientZoomGuard { done in
                pendingFlushes.append(done)
            }
            zoomGuard.pinchSettleDelay = .milliseconds(80)
            zoomGuard.flushTimeout = .seconds(1)
            zoomGuard.maxWait = .seconds(2)
            var settled = 0
            zoomGuard.onSettled = { settled += 1 }

            zoomGuard.noteSmartZoom()
            var waiterDone = false
            let waiter = Task { @MainActor in
                await zoomGuard.waitIfNeeded()
                waiterDone = true
            }

            // Pass 1 flushes immediately (ordering behind CollectGeometryForSmartMagnificationGesture).
            try #require(await waitUntil { pendingFlushes.count == 1 })
            // Simulate a busy web process replying late (120 ms).
            try await Task.sleep(for: .milliseconds(120))
            #expect(!waiterDone)
            let pass1CompletedAt = ContinuousClock.now
            pendingFlushes.removeFirst()()

            // Pass 2 must wait out pinchSettleDelay after Pass 1 completes, then flush again.
            try #require(await waitUntil { pendingFlushes.count == 1 })
            #expect(ContinuousClock.now - pass1CompletedAt >= .milliseconds(70))
            #expect(!waiterDone)
            #expect(settled == 0)

            pendingFlushes.removeFirst()()
            await waiter.value
            #expect(waiterDone)
            #expect(settled == 1)
            #expect(!zoomGuard.isPendingForTesting)
        }

        @Test func transientZoomGuardExtendsDuringFlushAndCapsWaitAndHungFlush() async throws {
            var pendingFlushes: [@MainActor () -> Void] = []
            let zoomGuard = TransientZoomGuard { done in
                pendingFlushes.append(done)
            }
            zoomGuard.pinchSettleDelay = .milliseconds(40)
            zoomGuard.flushTimeout = .seconds(1)

            zoomGuard.notePinchEnded()
            let waiter = Task { @MainActor in
                await zoomGuard.waitIfNeeded()
            }
            try #require(await waitUntil { pendingFlushes.count == 1 })

            // A second zoom arrives while the first flush is still in flight.
            zoomGuard.notePinchEnded()
            pendingFlushes.removeFirst()()
            try #require(await waitUntil { pendingFlushes.count == 1 })
            pendingFlushes.removeFirst()()
            await waiter.value
            #expect(!zoomGuard.isPendingForTesting)

            // Repeated zooms extending a single loop still respect maxWait.
            let cappedGuard = TransientZoomGuard { done in done() }
            cappedGuard.pinchSettleDelay = .milliseconds(80)
            cappedGuard.maxWait = .milliseconds(120)
            cappedGuard.notePinchEnded()
            let pusher = Task { @MainActor in
                for _ in 0..<25 {
                    try? await Task.sleep(for: .milliseconds(30))
                    cappedGuard.notePinchEnded()
                }
            }
            let capStart = ContinuousClock.now
            await cappedGuard.waitIfNeeded()
            #expect(ContinuousClock.now - capStart < .milliseconds(350))
            pusher.cancel()
            cappedGuard.cancel()

            // A hung web process hits flushTimeout instead of stalling navigation,
            // and a late callback afterwards is ignored safely.
            var staleDone: (@MainActor () -> Void)?
            let hungGuard = TransientZoomGuard { done in
                staleDone = done
            }
            hungGuard.pinchSettleDelay = .milliseconds(20)
            hungGuard.flushTimeout = .milliseconds(60)
            let start = ContinuousClock.now
            hungGuard.notePinchEnded()
            await hungGuard.waitIfNeeded()
            #expect(ContinuousClock.now - start < .milliseconds(400))
            #expect(!hungGuard.isPendingForTesting)
            staleDone?()
        }

        @Test func transientZoomGuardCancelWakesWaitersImmediately() async {
            var flushStarted = false
            let zoomGuard = TransientZoomGuard { _ in
                flushStarted = true
            }
            zoomGuard.pinchSettleDelay = .milliseconds(20)
            zoomGuard.flushTimeout = .seconds(5)
            zoomGuard.maxWait = .seconds(5)

            zoomGuard.notePinchEnded()
            let waiter = Task { @MainActor in
                await zoomGuard.waitIfNeeded()
            }
            #expect(await waitUntil { flushStarted })

            let cancelStart = ContinuousClock.now
            zoomGuard.cancel()
            await waiter.value
            #expect(ContinuousClock.now - cancelStart < .milliseconds(200))
            #expect(!zoomGuard.isPendingForTesting)

            // Closed guard ignores further events.
            zoomGuard.notePinchEnded()
            zoomGuard.noteSmartZoom()
            #expect(!zoomGuard.isPendingForTesting)
        }

        @Test func sameDocumentFragmentDetectionSkipsOnlyInPageAnchorJumps() {
            let page = URL(string: "https://example.com/doc")!
            let sectionA = URL(string: "https://example.com/doc#a")!
            let sectionB = URL(string: "https://example.com/doc#b")!
            let other = URL(string: "https://example.com/other#a")!

            #expect(TabController.isSameDocumentNavigation(from: page, to: sectionA, navigationType: .linkActivated, httpMethod: "GET"))
            #expect(TabController.isSameDocumentNavigation(from: sectionA, to: sectionB, navigationType: .linkActivated, httpMethod: "GET"))

            #expect(!TabController.isSameDocumentNavigation(from: sectionA, to: page, navigationType: .backForward, httpMethod: "GET"))
            #expect(!TabController.isSameDocumentNavigation(from: page, to: other, navigationType: .linkActivated, httpMethod: "GET"))
            #expect(!TabController.isSameDocumentNavigation(from: page, to: page, navigationType: .other, httpMethod: "GET"))
            #expect(!TabController.isSameDocumentNavigation(from: sectionA, to: sectionB, navigationType: .reload, httpMethod: "GET"))
            #expect(!TabController.isSameDocumentNavigation(from: page, to: sectionA, navigationType: .formSubmitted, httpMethod: "POST"))
        }

        @Test func pageViewPresentationFlushRunsOnRealWebView() async throws {
            func flush(_ page: PageView, timeout: Duration = .seconds(2)) async -> Bool {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    var resumed = false
                    var timer: Task<Void, Never>?
                    let finish: @MainActor (Bool) -> Void = { ok in
                        guard !resumed else { return }
                        resumed = true
                        timer?.cancel()
                        timer = nil
                        continuation.resume(returning: ok)
                    }
                    PageView.afterNextPresentationUpdate(on: page) { finish(true) }
                    if !resumed {
                        timer = Task { @MainActor in
                            try? await Task.sleep(for: timeout)
                            finish(false)
                        }
                    }
                }
            }

            let page = PageView(frame: NSRect(x: 0, y: 0, width: 200, height: 200), configuration: .forTests)
            // Blank page (no running process yet): fires cleanly without hanging.
            #expect(await flush(page))

            // Loaded page: fires after WebContent presentation update.
            try await PageLoader.load("<!doctype html><html><body>Zoom</body></html>", in: page)
            #expect(await flush(page))

            page.closePage()
            // Closed page still completes immediately.
            #expect(await flush(page))
        }
    }
}
