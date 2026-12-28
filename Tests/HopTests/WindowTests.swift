import Foundation
import Testing
@testable import Hop

extension AllTests {
    /// More main windows, as in Arc: each with its own tabs over the same
    /// spaces, pinned tabs and favorites.
    @MainActor @Suite(.serialized) struct WindowTests {
        init() {
            _ = Scratch.folder
        }

        /// Drain the main queue so `Library.passOnSoon()` (`DispatchQueue.main.async`) completes deterministically.
        func settle() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        @Test func aWindowSharesPinsButNotToday() async throws {
            let main = Scratch.browser()
            let pinned = main.newTab(URL(string: "about:blank#pin"))
            main.togglePin(pinned)
            let unpinned = main.newTab(URL(string: "about:blank#today"))
            let window = try #require(Browser.makeWindow(id: UUID(), library: main.library))
            defer { window.closeWindow() }

            #expect(window.currentSpace.pinned.tabIDs == main.currentSpace.pinned.tabIDs)
            // Its own copy of the pinned tab: a page can only be in one window.
            let copy = try #require(window.tabs[pinned.id])
            #expect(copy !== pinned)
            #expect(copy.url == pinned.pinnedURL)
            #expect(window.currentSpace.today.isEmpty)
            #expect(window.tabs[unpinned.id] == nil)

            // A tab pinned in one window is pinned in the other.
            let mine = window.newTab(URL(string: "about:blank#mine"))
            #expect(!main.currentSpace.today.contains(mine.id))
            window.togglePin(mine)
            await settle()
            #expect(main.currentSpace.pinned.tabIDs.contains(mine.id))
            #expect(main.tabs[mine.id]?.pinnedURL == mine.pinnedURL)
            #expect(mine.pinnedURL != nil)
            #expect(main.tabs[mine.id] !== mine)
            // Unpinned there, it leaves the other window; it's still a tab where it was unpinned.
            window.togglePin(mine)
            await settle()
            #expect(!main.currentSpace.pinned.tabIDs.contains(mine.id))
            #expect(main.tabs[mine.id] == nil)
            #expect(window.currentSpace.today.contains(mine.id))

            // Removing a pinned tab removes every window's copy, and a selected copy gives way.
            window.select(copy)
            main.remove(pinned)
            await settle()
            #expect(window.tabs[pinned.id] == nil)
            #expect(window.currentSpace.selectedTabID != pinned.id)
        }

        /// A pinned tab that goes in one window leaves nothing behind in the others.
        @Test(arguments: ["tab", "space"])
        func aTabRemovedElsewhereLeavesNothingToWake(_ removed: String) async throws {
            let main = Scratch.browser()
            defer { main.library.teardownForTests() }
            let window = try #require(Browser.makeWindow(id: UUID(), library: main.library))
            let space = main.createSpace(name: "Work", tint: .green, profileID: main.currentSpace.profileID)
            let pinned = main.newTab(URL(string: "about:blank#pin"), in: space)
            main.togglePin(pinned)
            await settle()
            let copy = try #require(window.tabs[pinned.id])
            copy.wakePicture = KeptPicture(Data([0xFF, 0xD8, 0xFF, 0xD9]), size: CGSize(width: 10, height: 10), inMemory: true)
            KeptPlace.remember("[\"about:blank#pin\",\"#s\",\"\",50,0]", for: copy.id, in: window.windowID, keeping: [copy.id])
            if removed == "tab" { main.remove(pinned) } else { main.delete(space) }
            await settle()
            #expect(window.tabs[copy.id] == nil)
            #expect(!KeptPlace.hasKept(for: copy.id, in: window.windowID))
            #expect(copy.wakePicture == nil)
        }

        @Test func aTabArchivedElsewhereDoesntUndoAPin() async throws {
            let main = Scratch.browser()
            let window = try #require(Browser.makeWindow(id: UUID(), library: main.library))
            defer { window.closeWindow() }
            let pin = main.newTab(URL(string: "about:blank#pin"))
            let old = window.newTab(URL(string: "about:blank#old"))
            // In the same moment, before either reaches the other window.
            main.togglePin(pin)
            window.archiveTab(old)
            await settle()
            #expect(main.currentSpace.pinned.tabIDs.contains(pin.id))
            #expect(main.tabs[pin.id] != nil)
            #expect(window.currentSpace.pinned.tabIDs.contains(pin.id))
            #expect(window.tabs[old.id] == nil)
        }

        @Test func movingOverKeepsAStartingSpaceAnotherWindowUses() async throws {
            let main = Scratch.browser()
            let window = try #require(Browser.makeWindow(id: UUID(), library: main.library))
            defer { window.closeWindow() }
            let start = main.currentSpace
            let kept = window.newTab(URL(string: "about:blank#kept"))
            let work = ArcSidebar.Space(name: "Work", profile: "Default",
                                        pinned: [.item(.init(title: "Docs", url: URL(string: "https://example.com/docs")!))])
            _ = main.migrate(ImportBundle(source: .arc, sidebar: ArcSidebar(favoritesByProfile: [:], spaces: [work])))
            await settle()
            // Empty here, but not in the other window: it stays, and so does that window's tab.
            #expect(main.space(start.id) != nil)
            #expect(window.space(start.id) != nil)
            #expect(window.tabs[kept.id] != nil)
            #expect(window.spaces.contains { $0.name == "Work" })
        }

        @Test func movingOverIntoASpaceAnotherWindowJustPinnedIn() async throws {
            let main = Scratch.browser()
            let window = try #require(Browser.makeWindow(id: UUID(), library: main.library))
            defer { window.closeWindow() }
            let start = main.currentSpace
            let kept = window.newTab(URL(string: "about:blank#kept"))
            // Pinned there, and before that reaches this window, a move-over
            // brings a space of the same name and profile, which merges into it.
            window.togglePin(kept)
            let same = ArcSidebar.Space(name: start.name, profile: "Default",
                                        pinned: [.item(.init(title: "Docs", url: URL(string: "https://example.com/docs")!))])
            _ = main.migrate(ImportBundle(source: .arc, sidebar: ArcSidebar(favoritesByProfile: [:], spaces: [same])))
            await settle()
            for browser in [main, window] {
                let space = try #require(browser.space(start.id))
                #expect(space.pinned.tabIDs.contains(kept.id))
                #expect(space.pinned.tabIDs.count == 2)
            }
        }

        @Test func spacesStayTheSameInEveryWindow() async throws {
            let main = Scratch.browser()
            let window = try #require(Browser.makeWindow(id: UUID(), library: main.library))
            defer { window.closeWindow() }
            let space = main.createSpace(name: "Work", tint: .green, profileID: main.profiles[0].id)
            await settle()
            #expect(window.spaces.map(\.name) == main.spaces.map(\.name))
            // Each window is where it is: making a space there didn't move this one.
            #expect(window.currentSpace.name != "Work")
            window.update(try #require(window.space(space.id)), name: "Office", tint: .purple, profileID: space.profileID)
            await settle()
            #expect(space.name == "Office")
            #expect(space.tint == .purple)
            main.delete(space)
            await settle()
            #expect(window.space(space.id) == nil)
            #expect(window.spaces.count == main.spaces.count)
        }

        @Test func otherWindowsAreSavedAndComeBack() throws {
            let main = Scratch.browser()
            let pinned = main.newTab(URL(string: "https://window.invalid/pinned"))
            main.togglePin(pinned)
            let id = UUID()
            let window = try #require(Browser.makeWindow(id: id, library: main.library))
            defer { window.closeWindow() }
            let tab = window.newTab(URL(string: "https://window.invalid/kept"))
            // Its copy of the pinned tab had wandered off.
            window.sleep(try #require(window.tabs[pinned.id]))
            window.tabs[pinned.id]?.url = URL(string: "https://window.invalid/elsewhere")
            main.saveNow()

            let reloaded = Browser.load()
            let saved = try #require(reloaded.library.windowsToRestore.first { $0.id == id })
            #expect(saved.tabs.map(\.url).contains(tab.url))
            #expect(reloaded.currentSpace.today.compactMap { reloaded.tabs[$0]?.url } != [tab.url])
            let again = try #require(Browser.makeWindow(id: id, library: reloaded.library))
            defer { again.closeWindow() }
            #expect(again.currentSpace.today.compactMap { again.tabs[$0]?.url } == [tab.url])
            #expect(again.selectedTab?.url == tab.url)
            // Its pinned tab comes back where it was in this window, still pinned to its page.
            #expect(again.tabs[pinned.id]?.url == URL(string: "https://window.invalid/elsewhere"))
            #expect(again.tabs[pinned.id]?.pinnedURL == pinned.pinnedURL)
            #expect(again.currentSpace.pinned.tabIDs.contains(pinned.id))
            #expect(reloaded.library.windowsToRestore.isEmpty)

            // Closed by hand, its unpinned tabs go to the archive, and it's not saved again.
            again.closeWindow()
            #expect(reloaded.archive.first?.url == tab.url)
            #expect(reloaded.library.browsers.count == 1)
            reloaded.saveNow()
            #expect(Browser.load().library.windowsToRestore.isEmpty)
        }

        @Test func aLinkOpensInANewWindowInItsSpace() throws {
            let main = Scratch.browser()
            let id = UUID()
            let url = URL(string: "https://window.invalid/linked")!
            main.library.opening[id] = Library.Opening(spaceID: main.currentSpaceID, url: url)
            let window = try #require(Browser.makeWindow(id: id, library: main.library))
            defer { window.closeWindow() }
            #expect(window.selectedTab?.url == url)
            #expect(window.currentSpaceID == main.currentSpaceID)
            #expect(!main.tabs.values.contains { $0.url == url })
        }

        @Test func splitsStayPerWindowAndSurviveRemoteRemoval() async throws {
            let main = Scratch.browser()
            let p1 = main.newTab(URL(string: "about:blank#p1"))
            let p2 = main.newTab(URL(string: "about:blank#p2"))
            main.togglePin(p1)
            main.togglePin(p2)
            let window = try #require(Browser.makeWindow(id: UUID(), library: main.library))
            defer { window.closeWindow() }

            // Split the pinned pair only in the secondary window; main stays unsplit.
            let w1 = try #require(window.tabs[p1.id])
            let w2 = try #require(window.tabs[p2.id])
            window.select(w1)
            window.openInSplit(w2, placement: .trailing, focusIncoming: false)
            #expect(window.visibleSplit?.tabs.map(\.id) == [p1.id, p2.id])
            #expect(main.currentSpace.splits.isEmpty)

            // Removing p2 in main dissolves the split cleanly in window and keeps w1 selected.
            main.remove(p2)
            await settle()
            #expect(window.currentSpace.splits.isEmpty)
            #expect(window.selectedTab?.id == p1.id)
            #expect(main.invariantViolations().isEmpty)
            #expect(window.invariantViolations().isEmpty)
        }

        @Test func batchedSpaceSyncPreservesLiveTabSameProfileAndSleepsCrossProfile() async throws {
            let main = Scratch.browser()
            let sameProfileSpace = main.createSpace(name: "Same", tint: .green, profileID: main.profiles[0].id)
            let workProfile = main.createProfile(named: "Work")
            let otherProfileSpace = main.createSpace(name: "Work", tint: .orange, profileID: workProfile.id)
            let home = main.spaces[0]
            main.switchToSpace(home)

            let p1 = main.newTab(URL(string: "about:blank#same"))
            let p2 = main.newTab(URL(string: "about:blank#cross"))
            main.togglePin(p1)
            main.togglePin(p2)

            let window = try #require(Browser.makeWindow(id: UUID(), library: main.library))
            defer { window.closeWindow() }
            let w1 = try #require(window.tabs[p1.id])
            let w2 = try #require(window.tabs[p2.id])
            window.wake(w1)
            window.wake(w2)
            let w1WebView = try #require(w1.webView)
            #expect(w2.isAwake)

            // Re-home p1 from home → sameProfileSpace (same profile) in one batch.
            home.forget(p1.id)
            sameProfileSpace.pinned.append(.tab(p1.id))
            p1.spaceID = sameProfileSpace.id
            await settle()

            // Window 2 keeps the exact same live BrowserTab and WKWebView instance.
            #expect(window.tabs[p1.id] === w1)
            #expect(window.tabs[p1.id]?.webView === w1WebView)
            #expect(window.tabs[p1.id]?.spaceID == sameProfileSpace.id)
            #expect(window.invariantViolations().isEmpty)

            // Re-home p2 from home → otherProfileSpace (different profile) in one batch.
            main.sleep(p2)
            home.forget(p2.id)
            otherProfileSpace.pinned.append(.tab(p2.id))
            p2.spaceID = otherProfileSpace.id
            await settle()

            // Window 2 sleeps its copy so it rebinds to Work's WKWebsiteDataStore on wake.
            #expect(window.tabs[p2.id] === w2)
            #expect(!w2.isAwake)
            #expect(window.tabs[p2.id]?.spaceID == otherProfileSpace.id)
            #expect(window.invariantViolations().isEmpty)
            #expect(main.invariantViolations().isEmpty)
        }
    }
}
