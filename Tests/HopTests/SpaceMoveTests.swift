import Foundation
import Testing
@testable import Hop

extension AllTests {
    @MainActor @Suite(.serialized) struct SpaceMoveTests {
        init() { _ = Scratch.folder }

        func settle() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        @Test func moveTodayTabSameAndDifferentProfile() throws {
            let browser = Scratch.browser()
            let personal = browser.spaces[0]
            let same = browser.createSpace(name: "Side", tint: .teal, profileID: personal.profileID)
            let workProfile = browser.createProfile(named: "Work")
            let work = browser.createSpace(name: "Work", tint: .orange, profileID: workProfile.id)
            browser.switchToSpace(personal)

            let stay = browser.newTab(URL(string: "about:blank#stay"))
            let moving = browser.newTab(URL(string: "about:blank#move"))
            let originalWebView = try #require(moving.webView)
            #expect(browser.selectedTab === moving)

            // Same profile: stays awake with the exact same webView, lands at top of dest Today,
            // and source reselects the previous tab.
            browser.moveToSpace(.tab(moving.id), to: same)
            #expect(moving.spaceID == same.id)
            #expect(moving.webView === originalWebView)
            #expect(same.today.first == moving.id)
            #expect(!personal.today.contains(moving.id))
            #expect(browser.selectedTab === stay)
            #expect(same.selectedTabID == moving.id)
            #expect(browser.invariantViolations().isEmpty)

            // Cross profile: sleeps so it wakes under Work's data store.
            browser.moveToSpace(.tab(moving.id), to: work)
            #expect(moving.spaceID == work.id)
            #expect(!moving.isAwake)
            #expect(work.today.first == moving.id)
            #expect(!same.today.contains(moving.id))
            #expect(browser.invariantViolations().isEmpty)

            browser.switchToSpace(work)
            #expect(moving.webView?.configuration.websiteDataStore === browser.dataStore(for: workProfile.id))
            #expect(browser.invariantViolations().isEmpty)
        }

        @Test func movePinnedAndFavoriteAcrossWindows() async throws {
            let main = Scratch.browser()
            let home = main.spaces[0]
            let same = main.createSpace(name: "Same", tint: .green, profileID: home.profileID)
            let workProfile = main.createProfile(named: "Work")
            let work = main.createSpace(name: "Work", tint: .orange, profileID: workProfile.id)
            main.switchToSpace(home)

            // Pin inside a folder; moving the tab alone leaves the folder behind.
            main.newFolder()
            let folderID = try #require(home.pinned.folders.first?.id)
            let pin = main.newTab(URL(string: "https://example.com/pin"))
            main.move(pin.id, to: .into(folderID))
            let fav = main.newTab(URL(string: "https://example.com/fav"))
            main.addToFavorites(fav)

            let window = try #require(Browser.makeWindow(id: UUID(), library: main.library))
            defer { window.closeWindow() }
            let wPin = try #require(window.tabs[pin.id])
            let wFav = try #require(window.tabs[fav.id])
            window.wake(wPin)
            window.wake(wFav)
            let wPinWebView = try #require(wPin.webView)

            // Same-profile pinned tab move: Window 2 keeps its live web view.
            main.moveToSpace(.tab(pin.id), to: same)
            await settle()
            #expect(home.pinned.node(folderID) != nil)
            #expect(!home.pinned.tabIDs.contains(pin.id))
            #expect(same.pinned.tabIDs == [pin.id])
            #expect(pin.pinnedURL == URL(string: "https://example.com/pin"))
            #expect(window.tabs[pin.id] === wPin)
            #expect(window.tabs[pin.id]?.webView === wPinWebView)
            #expect(window.tabs[pin.id]?.spaceID == same.id)
            #expect(main.invariantViolations().isEmpty)
            #expect(window.invariantViolations().isEmpty)

            // Cross-profile favorite move: stays favorite in Work, sleeps in Window 2.
            main.moveToSpace(.tab(fav.id), to: work)
            await settle()
            #expect(work.favorites == [fav.id])
            #expect(home.favorites.isEmpty)
            #expect(!wFav.isAwake)
            #expect(window.space(work.id)?.favorites == [fav.id])
            #expect(main.invariantViolations().isEmpty)
            #expect(window.invariantViolations().isEmpty)
        }

        @Test func moveNestedFolderPreservesStructureAndSyncs() async throws {
            let main = Scratch.browser()
            let home = main.spaces[0]
            let dest = main.createSpace(name: "Archive", tint: .purple, profileID: home.profileID)
            main.switchToSpace(home)

            main.newFolder()
            let parentID = try #require(home.pinned.folders.first?.id)
            main.renameFolder(parentID, to: "Parent")
            main.newFolder(parent: parentID)
            let childID = try #require(home.pinned.folders.first { $0.id != parentID }?.id)
            main.renameFolder(childID, to: "Child")
            let t1 = main.newTab(URL(string: "https://example.com/1"))
            let t2 = main.newTab(URL(string: "https://example.com/2"))
            main.move(t1.id, to: .into(parentID))
            main.move(t2.id, to: .into(childID))
            // Split both tabs inside the folder: the split should travel with the folder.
            main.select(t1)
            main.openInSplit(t2, placement: .trailing, focusIncoming: true)

            let window = try #require(Browser.makeWindow(id: UUID(), library: main.library))
            defer { window.closeWindow() }

            main.moveToSpace(.folder(parentID), to: dest)
            await settle()

            #expect(home.pinned.isEmpty)
            #expect(home.splits.isEmpty)
            #expect(dest.pinned.folders.map(\.folder.name) == ["Parent", "Child"])
            // Child was inserted into Parent before t1, so tree order is Child(t2) then t1.
            #expect(dest.pinned.tabIDs == [t2.id, t1.id])
            #expect(dest.splits.count == 1)
            #expect(dest.splits[0].tabIDs == [t1.id, t2.id])
            #expect(window.space(dest.id)?.pinned.folders.map(\.folder.name) == ["Parent", "Child"])
            #expect(main.invariantViolations().isEmpty)
            #expect(window.invariantViolations().isEmpty)
        }

        @Test func moveSingleTabOutOfSplitAndWholeSplit() throws {
            let browser = Scratch.browser()
            let home = browser.spaces[0]
            let dest = browser.createSpace(name: "Work", tint: .green, profileID: home.profileID)
            browser.switchToSpace(home)

            let a = browser.newTab(URL(string: "about:blank#a"))
            let b = browser.newTab(URL(string: "about:blank#b"))
            let c = browser.newTab(URL(string: "about:blank#c"))
            browser.select(a)
            browser.openInSplit(b, placement: .trailing, focusIncoming: true)
            browser.openInSplit(c, placement: .trailing, focusIncoming: true)
            #expect(browser.visibleSplit?.tabs.map(\.id) == [a.id, b.id, c.id])

            // Move one selected tab out of 3-pane split: remaining 2 stay split and partner gets selected.
            browser.moveToSpace(.tab(c.id), to: dest)
            #expect(home.splits.count == 1)
            #expect(home.splits[0].tabIDs == [a.id, b.id])
            #expect(browser.selectedTab === b)
            #expect(dest.today == [c.id])
            #expect(dest.splits.isEmpty)
            #expect(browser.invariantViolations().isEmpty)

            // Make a mixed Pinned + Today split and move the whole split together.
            browser.togglePin(a)
            let splitID = try #require(home.splits.first?.id)
            browser.setSplitWidths([0.35, 0.65], for: splitID)
            browser.moveToSpace(.split(splitID), to: dest)

            #expect(home.splits.isEmpty)
            #expect(dest.splits.count == 1)
            #expect(dest.splits[0].id == splitID)
            #expect(dest.splits[0].tabIDs == [a.id, b.id])
            #expect(abs(dest.splits[0].fraction - 0.35) < 0.001)
            #expect(dest.pinned.tabIDs == [a.id])
            #expect(dest.today.first == b.id)
            #expect(browser.invariantViolations().isEmpty)
        }

        @Test func moveToDeletedDestinationIsNoOpAndCommandBarFindsSpace() async throws {
            let main = Scratch.browser()
            let work = main.createSpace(name: "Work", tint: .blue, profileID: main.profiles[0].id)
            main.switchToSpace(main.spaces[0])
            let tab = main.newTab(URL(string: "https://example.com/"))

            // Command bar offers "Move Tab to “Work”" ahead of search when typed cleanly.
            let items = CommandSearch.items(for: CommandBarModel(typed: "move to work"), in: main)
            #expect(items.first?.id == "m-" + work.id.uuidString)

            // If another window deletes Work before move runs, moveToSpace is a safe no-op.
            let window = try #require(Browser.makeWindow(id: UUID(), library: main.library))
            defer { window.closeWindow() }
            let windowWork = try #require(window.space(work.id))
            window.delete(windowWork)
            main.moveToSpace(.tab(tab.id), to: work)
            await settle()
            #expect(tab.spaceID == main.spaces[0].id)
            #expect(main.invariantViolations().isEmpty)
            #expect(window.invariantViolations().isEmpty)
        }

        @Test func dragSessionAimsAtSpaceDotsWithHaloAndTieBreaker() {
            let session = TabDragSession()
            let personal = UUID(), work = UUID(), play = UUID()
            session.spaceDots = [
                personal: CGRect(x: 100, y: 780, width: 18, height: 24),
                work: CGRect(x: 122, y: 780, width: 18, height: 24),
                play: CGRect(x: 144, y: 780, width: 18, height: 24),
            ]
            session.sidebarFrame = CGRect(x: 0, y: 0, width: 280, height: 820)
            session.begin(.tab(UUID()), at: CGPoint(x: 109, y: 790))
            // Current space's own dot is ignored.
            #expect(session.aimAtSpaces(excluding: personal) == nil)
            // Inside the 6pt halo of work's dot hits work.
            session.location = CGPoint(x: 118, y: 790)
            #expect(session.aimAtSpaces(excluding: personal) == work)
            #expect(session.spaceTarget == work)
            // Tie-breaker between work (midX=131) and play (midX=153) picks the closer center.
            session.location = CGPoint(x: 143, y: 790)
            #expect(session.aimAtSpaces(excluding: personal) == play)
            // Disallowed (private window) or slid-out peeking sidebar clears target.
            #expect(session.aimAtSpaces(excluding: personal, allowed: false) == nil)
            #expect(session.spaceTarget == nil)
            session.peekSlidOut = true
            #expect(session.aimAtSpaces(excluding: personal) == nil)
            #expect(session.spaceTarget == nil)
            session.peekSlidOut = false
            // A hidden sidebar keeps its dots, out of sight: none is a target.
            session.sidebarFrame = .zero
            #expect(session.aimAtSpaces(excluding: personal) == nil)
        }
    }
}
