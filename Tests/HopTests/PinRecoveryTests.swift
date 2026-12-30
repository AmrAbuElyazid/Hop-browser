import Foundation
import Testing
@testable import Hop

extension AllTests {
    /// Tabs that stop being pinned, or whose pin goes, aren't lost.
    @MainActor @Suite(.serialized) struct PinRecoveryTests {
        private func address(_ name: String) -> URL { URL(string: "about:blank#\(name)")! }

        /// Pinned, asleep at its pinned page, and not opened for three days.
        private func oldPin(_ name: String, in browser: Browser) -> BrowserTab {
            let tab = browser.newTab(address(name), select: false)
            browser.togglePin(tab)
            browser.sleep(tab, keepingState: false)
            tab.lastActive = .now.addingTimeInterval(-3 * 24 * 3600)
            return tab
        }

        private func settle() async {
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        }

        private func waitUntil(timeout: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while !condition() {
                if ContinuousClock.now >= deadline { return false }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return true
        }

        // MARK: - Unpinning

        @Test func anUnpinnedTabGetsTheFullArchiveTime() {
            let browser = Scratch.browser()
            let front = browser.newTab(address("front"))
            let pin = oldPin("pin", in: browser), favorite = oldPin("favorite", in: browser)
            browser.addToFavorites(favorite)
            browser.togglePin(pin)
            browser.move(favorite.id, to: .after(pin.id))
            #expect(browser.currentSpace.today == [pin.id, favorite.id, front.id])

            browser.runHousekeeping(now: .now)
            #expect(browser.currentSpace.today == [pin.id, favorite.id, front.id])
            browser.runHousekeeping(now: .now.addingTimeInterval(11 * 3600))
            #expect(browser.currentSpace.today == [pin.id, favorite.id, front.id])
            browser.runHousekeeping(now: .now.addingTimeInterval(13 * 3600))
            #expect(browser.currentSpace.today == [front.id])
        }

        @Test func reorderingTodayDoesntRestartTheArchiveTime() {
            let browser = Scratch.browser()
            let front = browser.newTab(address("front"))
            let old = browser.newTab(address("old"), select: false)
            browser.sleep(old, keepingState: false)
            old.lastActive = .now.addingTimeInterval(-3 * 24 * 3600)
            browser.move(old.id, to: .after(front.id))
            browser.runHousekeeping(now: .now)
            #expect(browser.currentSpace.today == [front.id])
        }

        @Test func aDeletedFoldersTabsStayInTodayInTheirOrder() throws {
            let browser = Scratch.browser()
            let front = browser.newTab(address("front"))
            browser.newFolder()
            let folder = try #require(browser.currentSpace.pinned.folders.first?.folder.id)
            browser.newFolder(parent: folder)
            let nested = try #require(browser.currentSpace.pinned.folders.last?.folder.id)
            let tabs = ["one", "two", "three"].map { oldPin($0, in: browser) }
            browser.move(tabs[0].id, to: .into(folder))
            browser.move(tabs[1].id, to: .into(nested))
            browser.move(tabs[2].id, to: .into(folder))
            let order = browser.currentSpace.pinned.tabIDs
            #expect(order.count == 3)

            browser.deleteFolder(folder)
            #expect(browser.currentSpace.pinned.isEmpty)
            #expect(browser.currentSpace.today == order + [front.id])
            browser.runHousekeeping(now: .now)
            #expect(browser.currentSpace.today == order + [front.id])
        }

        // MARK: - Removing

        @Test func aRemovedPinComesBackWhereItWas() throws {
            let browser = Scratch.browser()
            browser.newTab(address("front"))
            browser.newFolder()
            let folder = try #require(browser.currentSpace.pinned.folders.first?.folder.id)
            let tabs = ["one", "two", "three"].map { oldPin($0, in: browser) }
            for tab in tabs { browser.move(tab.id, to: .into(folder)) }
            let before = browser.currentSpace.pinned.tabIDs

            browser.remove(tabs[1])
            browser.remove(tabs[0])
            #expect(browser.currentSpace.pinned.tabIDs == [tabs[2].id])
            browser.reopenClosed()
            browser.reopenClosed()
            #expect(browser.currentSpace.pinned.tabIDs == before)
            #expect(browser.currentSpace.pinned.location(of: tabs[1].id)?.parent == folder)
            #expect(browser.selectedTab?.id == tabs[1].id)
            #expect(browser.selectedTab?.pinnedURL == address("two"))
            #expect(browser.invariantViolations().isEmpty)
        }

        @Test func aRemovedPinWhoseFolderIsGoneComesBackInPinned() throws {
            let browser = Scratch.browser()
            browser.newFolder()
            let folder = try #require(browser.currentSpace.pinned.folders.first?.folder.id)
            let pin = oldPin("pin", in: browser)
            browser.move(pin.id, to: .into(folder))
            browser.remove(pin)
            browser.deleteFolder(folder)
            browser.reopenClosed()
            #expect(browser.currentSpace.pinned == [.tab(pin.id)])
        }

        @Test func aRemovedFavoriteComesBackInEveryWindow() async throws {
            let main = Scratch.browser()
            let tabs = ["one", "two", "three"].map { oldPin($0, in: main) }
            for tab in tabs { main.addToFavorites(tab) }
            let window = try #require(Browser.makeWindow(id: UUID(), library: main.library))
            defer { window.closeWindow() }

            main.remove(tabs[1])
            await settle()
            #expect(window.tabs[tabs[1].id] == nil)
            main.reopenClosed()
            await settle()
            #expect(main.currentSpace.favorites == tabs.map(\.id))
            #expect(window.currentSpace.favorites == tabs.map(\.id))
            #expect(window.tabs[tabs[1].id]?.pinnedURL == address("two"))
            #expect(main.currentSpace.today.isEmpty)
        }

        @Test func aRemovedPinComesBackToItsSplit() {
            let browser = Scratch.browser()
            let a = browser.newTab(address("a")), b = browser.newTab(address("b"))
            browser.togglePin(a)
            browser.select(a)
            browser.openInSplit(b, placement: .trailing, focusIncoming: true)
            browser.remove(a)
            #expect(browser.visibleSplit == nil)
            browser.reopenClosed()
            #expect(browser.visibleSplit?.tabs.map(\.id) == [a.id, b.id])
            #expect(browser.currentSpace.pinned.tabIDs == [a.id])
        }

        // MARK: - Closing away from home

        @Test func aPinClosedAwayFromItsPageGoesBackThereWithItsHistory() async throws {
            let server = try LinkTestServer(pages: ["/home.html": "<title>Home</title>", "/deep.html": "<title>Deep</title>"])
            defer { server.stop() }
            let home = URL(string: server.baseURL + "/home.html")!, deep = URL(string: server.baseURL + "/deep.html")!
            let browser = Scratch.browser()
            let pin = browser.newTab(home)
            try #require(await waitUntil { pin.title == "Home" && !pin.isLoading })
            browser.togglePin(pin)
            browser.load(deep, in: pin)
            try #require(await waitUntil { pin.title == "Deep" && !pin.isLoading })

            browser.close(pin)
            #expect(pin.url == home)
            browser.reopenClosed()
            #expect(browser.selectedTab === pin)
            #expect(pin.url == deep)
            #expect(pin.pinnedURL == home)
            #expect(browser.currentSpace.pinned.tabIDs == [pin.id])
            #expect(browser.currentSpace.today.isEmpty)
            #expect(await waitUntil { pin.canGoBack && pin.webView?.url == deep })
        }

        @Test func aPinClosedAtItsPageIsntReopened() {
            let browser = Scratch.browser()
            let last = browser.newTab(address("last"))
            let pin = browser.newTab(address("pin"))
            browser.togglePin(pin)
            browser.close(last)
            browser.close(pin)
            browser.reopenClosed()
            #expect(browser.selectedTab?.id == last.id)
        }

        /// What you're doing in the pin now isn't replaced, and a pin removed
        /// in another window stays removed.
        @Test func aPinOpenedAgainOrRemovedSinceLeavesItsOldPageInToday() async throws {
            let main = Scratch.browser()
            let window = try #require(Browser.makeWindow(id: UUID(), library: main.library))
            defer { window.closeWindow() }
            let pin = main.newTab(address("pin"))
            main.togglePin(pin)
            main.load(address("deep"), in: pin)
            main.close(pin)
            main.select(pin)
            main.reopenClosed()
            #expect(main.tabs[pin.id] === pin)
            #expect(pin.url == address("pin"))
            #expect(main.currentSpace.today.count == 1)
            #expect(main.selectedTab?.url == address("deep"))
            #expect(main.selectedTab?.isPinned == false)
            #expect(main.invariantViolations().isEmpty)

            main.load(address("deeper"), in: pin)
            main.close(pin)
            await settle()
            window.remove(try #require(window.tabs[pin.id]))
            await settle()
            main.reopenClosed()
            window.reopenClosed()
            await settle()
            #expect(main.currentSpace.pinned.tabIDs == [pin.id])
            #expect(main.selectedTab?.url == address("deeper"))
            #expect(main.selectedTab?.isPinned == false)
            #expect(main.invariantViolations().isEmpty)
        }

        @Test func aSplitOfPinsClosedAwayFromTheirPagesComesBackWhole() throws {
            let browser = Scratch.browser()
            let other = browser.newTab(address("other"))
            let a = browser.newTab(address("a")), b = browser.newTab(address("b"))
            browser.togglePin(a)
            browser.togglePin(b)
            browser.select(a)
            browser.openInSplit(b, placement: .trailing, focusIncoming: true)
            browser.load(address("a-deep"), in: a)
            browser.load(address("b-deep"), in: b)

            browser.closeSelected()
            #expect(browser.selectedTab === other)
            #expect(a.url == address("a") && b.url == address("b"))
            browser.reopenClosed()
            #expect(browser.visibleSplit?.tabs.map(\.id) == [a.id, b.id])
            #expect(browser.selectedTab === b)
            #expect(a.url == address("a-deep") && b.url == address("b-deep"))
            #expect(browser.currentSpace.today == [other.id])
        }

        /// A pane that's asleep isn't unloaded, so there's nothing to bring back for it.
        @Test func aSleepingPaneOfAnUnloadedSplitKeepsItsPlace() throws {
            let browser = Scratch.browser()
            let a = browser.newTab(address("a")), b = browser.newTab(address("b"))
            browser.togglePin(a)
            browser.togglePin(b)
            browser.select(a)
            browser.openInSplit(b, placement: .trailing, focusIncoming: true)
            browser.load(address("a-deep"), in: a)
            browser.load(address("b-deep"), in: b)
            let split = try #require(browser.currentSpace.splits.first)
            let other = browser.newTab(address("other"))
            browser.sleep(a, keepingState: true)

            browser.unloadPinnedSplit(split, in: browser.currentSpace)
            #expect(a.url == address("a-deep") && b.url == address("b"))
            browser.reopenClosed()
            #expect(a.url == address("a-deep") && b.url == address("b-deep"))
            #expect(browser.currentSpace.today == [other.id])
        }

        // MARK: - Private windows

        /// Remembered while the window is open, as its closed tabs are, and
        /// gone with it.
        @Test func aPrivateWindowForgetsRemovedPinsAsItCloses() {
            _ = Scratch.browser()
            let browser = Browser.makePrivate(settings: AppSettings())
            let pin = browser.newTab(address("pin"))
            browser.togglePin(pin)
            browser.remove(pin)
            browser.reopenClosed()
            #expect(browser.currentSpace.pinned.tabIDs == [pin.id])
            browser.remove(browser.tabs[pin.id]!)
            browser.closeEverything()
            browser.reopenClosed()
            #expect(browser.tabs.isEmpty)
        }
    }
}
