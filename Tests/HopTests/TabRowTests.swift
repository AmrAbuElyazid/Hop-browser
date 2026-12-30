import SwiftUI
import Testing
@testable import Hop

extension AllTests {
    /// What the sidebar's rows and their menus say and do.
    @MainActor @Suite(.serialized) struct TabRowTests {
        private func open(_ name: String, in browser: Browser) -> BrowserTab {
            browser.newTab(URL(string: "https://\(name).example/")!)
        }

        /// A pinned tab asleep away from its pinned page, with history to go back to.
        private func asleepAwayFromHome(_ name: String, in browser: Browser) -> BrowserTab {
            let tab = open(name, in: browser)
            browser.move(tab.id, to: .pinnedEnd)
            browser.sleep(tab)
            tab.url = URL(string: "https://\(name).example/later")!
            tab.interactionState = Data([1, 2, 3])
            return tab
        }

        private func waitUntil(timeout: Duration, _ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while !condition() {
                if ContinuousClock.now >= deadline { return false }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return true
        }

        // MARK: Unloading

        @Test func aSleepingPinnedTabHasNothingToUnload() {
            let browser = Scratch.browser()
            let pinned = asleepAwayFromHome("pinned", in: browser)
            let today = open("today", in: browser)
            #expect(!pinned.canClose)
            browser.askToClose(pinned)
            #expect(pinned.url?.path() == "/later")
            #expect(pinned.interactionState == Data([1, 2, 3]))

            // Awake it can be unloaded, and a tab in Today closes either way.
            browser.select(pinned)
            #expect(pinned.canClose)
            browser.askToClose(pinned)
            #expect(!pinned.isAwake && pinned.url == pinned.pinnedURL)
            browser.select(pinned)
            browser.sleep(today)
            #expect(today.canClose)
            browser.askToClose(today)
            #expect(browser.tabs[today.id] == nil)
        }

        @Test func aSplitUnloadsOnlyItsPagesThatAreAwake() throws {
            let browser = Scratch.browser()
            let other = open("other", in: browser)
            let asleep = asleepAwayFromHome("asleep", in: browser)
            let awake = open("awake", in: browser)
            browser.move(awake.id, to: .pinnedEnd)
            browser.select(other)
            let record = SplitRecord(id: UUID(), tabIDs: [asleep.id, awake.id], widths: [0.5, 0.5])
            browser.currentSpace.splits = [record]
            browser.askToUnload(record, in: browser.currentSpace)
            #expect(!awake.isAwake)
            #expect(asleep.url?.path() == "/later")
            #expect(asleep.interactionState == Data([1, 2, 3]))
            #expect(browser.currentSpace.splits.map(\.id) == [record.id])
        }

        // MARK: What VoiceOver hears

        @Test func aRowSaysItsStateInWords() {
            let browser = Scratch.browser()
            let tab = open("page", in: browser)
            #expect(tab.spokenState == "")
            browser.move(tab.id, to: .pinnedEnd)
            #expect(tab.spokenState == "Pinned")
            tab.url = URL(string: "https://page.example/later")!
            #expect(tab.spokenState == "Pinned, Moved away from its pinned page")
            browser.sleep(tab)
            #expect(tab.spokenState == "Pinned, Asleep, Moved away from its pinned page")
        }

        // MARK: Names

        @Test func commandsAreFoundByTheirOldNamesToo() {
            let browser = Scratch.browser()
            let a = open("a", in: browser), b = open("b", in: browser)
            browser.openInSplit(b, beside: a)
            for (typed, id) in [("copy link", "c-copyURL"), ("copy url", "c-copyURL"), ("separate tab", "c-separateSplit"),
                                ("separate tabs", "c-separateSplit"), ("separate split view", "c-separateSplit")] {
                #expect(CommandSearch.items(for: CommandBarModel(typed: typed), in: browser).first?.id == id, "\(typed)")
            }
        }

        /// The command bar, the menu bar and Settings call a command the same.
        @Test func aCommandHasOneName() {
            #expect(CommandAction.copyURL.title == ShortcutAction.copyURL.title)
            #expect(CommandAction.separateSplit.title == ShortcutAction.separateSplit.title)
        }

        // MARK: Menus

        /// The menu's items, as they'd open.
        private func titles(_ menu: some View, in browser: Browser) -> [String] {
            let menu = NSHostingMenu(rootView: menu.environment(browser))
            menu.update()
            return menu.items.filter { !$0.isSeparatorItem && !$0.isHidden }.map(\.title)
        }

        @Test func aTabsMenuOffersOnlyWhatItCanDo() {
            let browser = Scratch.browser()
            let pinned = asleepAwayFromHome("pinned", in: browser)
            let today = open("today", in: browser)
            _ = open("front", in: browser)
            var menu = titles(TabMenu(tab: today), in: browser)
            #expect(menu.suffix(3) == ["Put to Sleep", "Close Tab", "Close Other Tabs"])
            #expect(menu.contains("Copy Link"))
            menu = titles(TabMenu(tab: pinned), in: browser)
            #expect(menu.contains("Remove from Pinned"))
            #expect(!menu.contains("Put to Sleep") && !menu.contains("Unload") && !menu.contains("Close Other Tabs"))
            browser.select(pinned)
            #expect(titles(TabMenu(tab: pinned), in: browser).contains("Unload"))
        }

        @Test func aSplitsMenuOffersOnlyWhatItCanDo() throws {
            let browser = Scratch.browser()
            let pinned = open("pinned", in: browser)
            browser.move(pinned.id, to: .pinnedEnd)
            let left = open("left", in: browser), right = open("right", in: browser), third = open("third", in: browser)
            func menu(_ tab: BrowserTab) throws -> [String] {
                titles(SplitRowMenu(split: try #require(browser.split(of: tab)), tab: tab), in: browser)
            }
            // Of two, one out is the whole split: said once.
            browser.openInSplit(right, beside: left)
            #expect(try menu(left).filter { $0.hasPrefix("Separate") } == ["Separate Tabs"])
            #expect(try menu(left).suffix(2) == ["Close Tabs", "Close Other Tabs"])
            browser.openInSplit(third, beside: right)
            #expect(try menu(left).filter { $0.hasPrefix("Separate") } == ["Separate “left.example”", "Separate Tabs"])

            // With a pinned tab: awake it unloads, asleep there's nothing to unload.
            browser.separateSplit(try #require(browser.split(of: left)).id)
            browser.openInSplit(left, beside: pinned)
            #expect(try menu(pinned).contains("Close & Unload"))
            browser.select(third)
            browser.sleep(pinned)
            #expect(try !menu(pinned).contains { $0.contains("Unload") || $0.hasPrefix("Close") })
            #expect(try menu(left).suffix(1) == ["Close Other Tabs"])
        }

        /// What pointing at an item says.
        private func help(_ title: String, in menu: some View, _ browser: Browser) -> String? {
            let menu = NSHostingMenu(rootView: menu.environment(browser))
            menu.update()
            return menu.items.first { $0.title == title }?.toolTip
        }

        @Test func freeingMemorySaysWhatHappensToYourPlace() throws {
            let browser = Scratch.browser()
            let a = open("a", in: browser), b = open("b", in: browser)
            browser.move(a.id, to: .pinnedEnd)
            browser.move(b.id, to: .pinnedEnd)
            let today = open("today", in: browser)
            _ = open("front", in: browser)
            #expect(help("Put to Sleep", in: TabMenu(tab: a), browser) == "Frees memory and keeps your place")
            #expect(help("Unload", in: TabMenu(tab: a), browser) == "Frees memory and goes back to the pinned page")
            // Closing is closing: nothing goes back.
            #expect(help("Close Tab", in: TabMenu(tab: today), browser) ?? "" == "")

            // A split's pages each go back to their own.
            browser.openInSplit(b, beside: a)
            let pinned = SplitRowMenu(split: try #require(browser.split(of: a)), tab: a)
            #expect(help("Unload Split View", in: pinned, browser) == "Frees memory and goes back to the pinned pages")
            browser.separateSplit(try #require(browser.split(of: a)).id)
            browser.openInSplit(today, beside: a)
            let mixed = SplitRowMenu(split: try #require(browser.split(of: a)), tab: a)
            #expect(help("Unload “a.example”", in: mixed, browser) == "Frees memory and goes back to the pinned page")
        }

        // MARK: Close Other Tabs

        @Test func closingOtherTabsLeavesPinnedTabsAndFavorites() {
            let browser = Scratch.browser()
            let pinned = open("pinned", in: browser), favorite = open("favorite", in: browser)
            browser.move(pinned.id, to: .pinnedEnd)
            browser.addToFavorites(favorite)
            let above = open("above", in: browser), kept = open("kept", in: browser), below = open("below", in: browser)
            let space = browser.currentSpace
            let away = browser.createSpace(name: "Away", tint: .green, profileID: space.profileID)
            let elsewhere = browser.newTab(URL(string: "https://elsewhere.example/")!, in: away)
            browser.switchToSpace(space)
            browser.select(above)
            // Closed on its own, it would go back to the pinned tab.
            above.openedFrom = pinned.id

            browser.closeOtherTabs(than: kept)
            #expect(space.today == [kept.id])
            #expect(browser.selectedTab === kept)
            #expect(space.pinned.tabIDs == [pinned.id] && space.favorites == [favorite.id])
            #expect(pinned.isAwake && favorite.isAwake)
            #expect(browser.tabs[elsewhere.id] === elsewhere)

            // ⇧⌘T brings each back, in the order they were.
            browser.reopenClosed()
            browser.reopenClosed()
            #expect(space.today == [kept.id, above.id, below.id])
        }

        @Test func closingOtherTabsKeepsThePinnedTabYouAreOnInFront() {
            let browser = Scratch.browser()
            let pinned = open("pinned", in: browser)
            browser.move(pinned.id, to: .pinnedEnd)
            let kept = open("kept", in: browser)
            _ = open("other", in: browser)
            browser.select(pinned)
            browser.closeOtherTabs(than: kept)
            #expect(browser.currentSpace.today == [kept.id])
            #expect(browser.selectedTab === pinned)
            // From a pinned tab there are no others: that's Archive Today's Tabs.
            #expect(browser.otherTabs(than: pinned).isEmpty)
        }

        @Test func closingOtherTabsKeepsItsSplitAndAnyWithAPinnedTab() {
            let browser = Scratch.browser()
            let pinned = open("pinned", in: browser)
            browser.move(pinned.id, to: .pinnedEnd)
            let borrowed = open("borrowed", in: browser)
            let left = open("left", in: browser), right = open("right", in: browser)
            let one = open("one", in: browser), two = open("two", in: browser)
            browser.openInSplit(borrowed, beside: pinned)
            browser.openInSplit(two, beside: one)
            browser.openInSplit(right, beside: left)
            #expect(browser.currentSpace.splits.count == 3)

            browser.closeOtherTabs(than: left)
            #expect(Set(browser.currentSpace.today) == [borrowed.id, left.id, right.id])
            #expect(browser.split(of: pinned)?.tabIDs == [pinned.id, borrowed.id])
            #expect(browser.split(of: left)?.tabIDs == [left.id, right.id])
        }

        @Test func everyTabClosedWithTheOthersComesBack() {
            let browser = Scratch.browser()
            let kept = open("kept", in: browser)
            for n in 0..<45 { browser.newTab(URL(string: "https://example.com/\(n)")!, select: false) }
            let before = browser.currentSpace.today
            browser.closeOtherTabs(than: kept)
            #expect(browser.currentSpace.today == [kept.id])
            for _ in 0..<45 { browser.reopenClosed() }
            #expect(Set(browser.currentSpace.today) == Set(before))
        }

        /// One with something not saved asks first, and staying on it keeps them all.
        @Test func closingOtherTabsAsksAPageWithSomethingNotSaved() async throws {
            let server = try LinkTestServer(pages: ["/draft.html": """
                <!doctype html><title>Draft</title><style>body { margin: 0 } a { display: block; height: 36px }</style>
                <a id="row" href="#" onclick="return false">something</a>
                <script>addEventListener('beforeunload', (e) => { e.preventDefault(); e.returnValue = '' })</script>
                """])
            defer { server.stop() }
            let page = try await LinkPage(#require(URL(string: server.baseURL + "/draft.html")), rows: ["row"], visible: true)
            defer { page.close() }
            try await page.click("row")
            _ = try await page.webView.callAsyncJavaScript("await new Promise((done) => setTimeout(done, 100))", contentWorld: .defaultClient)
            let browser = page.browser
            let kept = browser.newTab(URL(string: "about:blank#kept"), select: false)
            let other = browser.newTab(URL(string: "about:blank#other"), select: false)

            for (answer, left) in [(NSApplication.ModalResponse.alertSecondButtonReturn, 3), (.alertFirstButtonReturn, 1)] {
                browser.closeOtherTabs(than: kept)
                try #require(await waitUntil(timeout: .seconds(10)) { page.window.attachedSheet != nil })
                #expect(browser.tabs[other.id] === other)
                page.window.endSheet(try #require(page.window.attachedSheet), returnCode: answer)
                try #require(await waitUntil(timeout: .seconds(5)) { page.window.attachedSheet == nil && page.tab.closing == nil })
                try await Task.sleep(for: .milliseconds(300))
                #expect(browser.currentSpace.today.count == left)
            }
            #expect(browser.selectedTab === kept)
        }

        /// Asked again, a page that's stuck goes without a word. Those behind
        /// it in the queue still get to ask.
        @Test func aStuckPageDoesNotCloseTheOthersUnasked() async throws {
            let server = try LinkTestServer(pages: ["/draft.html": """
                <!doctype html><title>Draft</title><style>body { margin: 0 } a { display: block; height: 36px }</style>
                <a id="row" href="#" onclick="return false">something</a>
                <script>addEventListener('beforeunload', (e) => { e.preventDefault(); e.returnValue = '' })</script>
                """, "/busy.html": """
                <!doctype html><title>Busy</title>
                <script>addEventListener('beforeunload', (e) => { e.preventDefault(); e.returnValue = '' })</script>
                """])
            defer { server.stop() }
            let page = try await LinkPage(#require(URL(string: server.baseURL + "/draft.html")), rows: ["row"], visible: true)
            defer { page.close() }
            try await page.click("row")
            let browser = page.browser
            let stuck = browser.newTab(URL(string: server.baseURL + "/busy.html"), select: false, at: 0)
            browser.wake(stuck)
            let view = try #require(stuck.webView)
            try #require(await waitUntil(timeout: .seconds(10)) { !view.isLoading && stuck.title == "Busy" })
            let kept = browser.newTab(URL(string: "about:blank#kept"), select: false)
            try #require(browser.otherTabs(than: kept).map(\.id) == [stuck.id, page.tab.id])
            var answered = false
            view.evaluateJavaScript("for (const end = Date.now() + 4000; Date.now() < end;) {}", in: nil, in: .page) { _ in answered = true }

            browser.closeOtherTabs(than: kept)
            try await Task.sleep(for: .milliseconds(1200))
            try #require(!answered && stuck.closing != nil)
            browser.closeOtherTabs(than: kept)
            #expect(browser.tabs[page.tab.id] === page.tab)
            try #require(await waitUntil(timeout: .seconds(10)) { page.window.attachedSheet != nil })
            page.window.endSheet(try #require(page.window.attachedSheet), returnCode: .alertSecondButtonReturn)
            // You stayed on one, so all stay, also once the stuck one can answer.
            try #require(await waitUntil(timeout: .seconds(10)) { answered })
            try await Task.sleep(for: .milliseconds(300))
            #expect(Set(browser.currentSpace.today) == [page.tab.id, stuck.id, kept.id])
            #expect(page.window.attachedSheet == nil)
        }

        /// A page that asks before it goes, once something is done on it.
        private static let draft = """
            <!doctype html><title>Draft</title><style>body { margin: 0 } a { display: block; height: 36px }</style>
            <a id="row" href="#" onclick="return false">something</a>
            <script>addEventListener('beforeunload', (e) => { e.preventDefault(); e.returnValue = '' })</script>
            """

        /// Shows a tab's page in the window and does something on it.
        private func edit(_ tab: BrowserTab, in page: LinkPage) async throws {
            let view = try #require(tab.webView)
            view.frame = page.webView.frame
            page.window.contentView = view
            try #require(await waitUntil(timeout: .seconds(10)) { tab.title == "Draft" && view.url != nil && !view.isLoading })
            _ = try await view.callAsyncJavaScript("await new Promise((done) => setTimeout(done, 200))", contentWorld: .defaultClient)
            try await page.click("row", on: view)
            _ = try await view.callAsyncJavaScript("await new Promise((done) => setTimeout(done, 100))", contentWorld: .defaultClient)
        }

        private func answer(_ answer: NSApplication.ModalResponse, in page: LinkPage) async throws {
            try #require(await waitUntil(timeout: .seconds(10)) { page.window.attachedSheet != nil })
            page.window.endSheet(try #require(page.window.attachedSheet), returnCode: answer)
            try #require(await waitUntil(timeout: .seconds(5)) {
                page.window.attachedSheet == nil && page.browser.allPages.allSatisfy { $0.closing == nil }
            })
        }

        /// A peek closes with the tab under it, or as a page behind it comes
        /// to the front to ask, so it's asked too.
        @Test func closingOtherTabsAsksThePeekThatGoesWithThem() async throws {
            let server = try LinkTestServer(pages: ["/draft.html": Self.draft, "/plain.html": "<title>Plain</title>"])
            defer { server.stop() }
            let page = try await LinkPage(#require(URL(string: server.baseURL + "/plain.html")), rows: ["row"], visible: true)
            defer { page.close() }
            let browser = page.browser
            browser.window = page.window
            _ = browser.newTab(URL(string: "about:blank#other"), select: false)
            browser.peek(try #require(URL(string: server.baseURL + "/draft.html")), from: page.tab)
            let peek = try #require(browser.peek)
            try await edit(peek, in: page)

            // Over the tab that stays, it stays as well.
            browser.closeOtherTabs(than: page.tab)
            try await answer(.alertFirstButtonReturn, in: page)
            #expect(await waitUntil(timeout: .seconds(5)) { browser.currentSpace.today == [page.tab.id] })
            #expect(browser.peek === peek && peek.isAwake)

            let kept = browser.newTab(URL(string: "about:blank#kept"), select: false)
            browser.closeOtherTabs(than: kept)
            try await answer(.alertSecondButtonReturn, in: page)
            #expect(browser.peek === peek && peek.isAwake)
            #expect(browser.tabs[page.tab.id] === page.tab)
            browser.closeOtherTabs(than: kept)
            try await answer(.alertFirstButtonReturn, in: page)
            #expect(await waitUntil(timeout: .seconds(5)) { browser.peek == nil && browser.currentSpace.today == [kept.id] })
        }

        /// Those with nothing to say when you chose the command may have by the
        /// time another has decided: tabs woken since, one after the other,
        /// and a peek opened since.
        @Test func closingOtherTabsAsksWhatTurnsUpMeanwhile() async throws {
            let server = try LinkTestServer(pages: ["/draft.html": Self.draft, "/plain.html": "<title>Plain</title>"])
            defer { server.stop() }
            let page = try await LinkPage(#require(URL(string: server.baseURL + "/plain.html")), rows: ["row"], visible: true)
            defer { page.close() }
            let browser = page.browser, draft = try #require(URL(string: server.baseURL + "/draft.html"))
            browser.window = page.window
            // Of another site, or it would hold up the others' pages too.
            let stuck = browser.newTab(nil, select: false)
            browser.wake(stuck)
            let view = try #require(stuck.webView)
            view.loadHTMLString("<title>Stuck</title><script>addEventListener('beforeunload', (e) => { e.preventDefault() })</script>",
                                baseURL: URL(string: "http://stuck.example/"))
            let second = browser.newTab(draft, select: false), first = browser.newTab(draft, select: false)
            try #require(await waitUntil(timeout: .seconds(10)) {
                stuck.title == "Stuck" && !view.isLoading && [first, second].allSatisfy { $0.title == "Draft" && $0.webView?.isLoading == false }
            })
            for tab in [first, second] { browser.sleep(tab) }
            try #require(browser.otherTabs(than: page.tab).map(\.id) == [stuck.id, second.id, first.id])
            view.evaluateJavaScript("for (const end = Date.now() + 9000; Date.now() < end;) {}", in: nil, in: .page) { _ in }
            try await Task.sleep(for: .milliseconds(300))

            browser.closeOtherTabs(than: page.tab)
            #expect(stuck.closing != nil)
            browser.select(second)
            try await edit(second, in: page)
            #expect(stuck.closing != nil)
            // It asks, and the other is woken before you answer.
            try #require(await waitUntil(timeout: .seconds(10)) { page.window.attachedSheet != nil })
            #expect(second.askingToLeave)
            browser.select(first)
            try await edit(first, in: page)
            page.window.endSheet(try #require(page.window.attachedSheet), returnCode: .alertFirstButtonReturn)
            // That one asks as well, and a peek is opened before you answer.
            try #require(await waitUntil(timeout: .seconds(10)) { first.askingToLeave && page.window.attachedSheet != nil })
            browser.peek(draft, from: first)
            let peek = try #require(browser.peek)
            try await edit(peek, in: page)
            page.window.endSheet(try #require(page.window.attachedSheet), returnCode: .alertFirstButtonReturn)
            try #require(await waitUntil(timeout: .seconds(10)) { peek.askingToLeave && page.window.attachedSheet != nil })
            try await answer(.alertSecondButtonReturn, in: page)
            // You stayed on the last, so all stay.
            #expect(browser.peek === peek && peek.isAwake)
            for tab in [first, second, stuck] { #expect(browser.tabs[tab.id] === tab && tab.isAwake) }
        }
    }
}
