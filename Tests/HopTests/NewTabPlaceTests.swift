import AppKit
import SwiftUI
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// A tab opens at the end of Today, so the ones above keep their ⌘1–⌘8.
    @MainActor @Suite(.serialized) struct NewTabPlaceTests {
        private let link = URL(string: "about:blank#link")!

        /// A pinned tab, then `count` tabs in Today; the first of Today's in front.
        private func filled(_ count: Int) -> (browser: Browser, pinned: BrowserTab, today: [BrowserTab]) {
            let browser = Scratch.browser()
            let pinned = browser.newTab(URL(string: "about:blank#pinned"))
            browser.togglePin(pinned)
            let today = (1...count).map { browser.newTab(URL(string: "about:blank#\($0)"), select: false) }
            browser.currentSpace.today = today.map(\.id)
            browser.select(today[0])
            browser.arrivingTabID = nil
            return (browser, pinned, today)
        }

        /// The sidebar's list, too short for 40 tabs, in a window that's never shown.
        @MainActor private final class Sidebar {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 400),
                                  styleMask: [.borderless], backing: .buffered, defer: true)
            private var host = NSView()

            init(_ browser: Browser) {
                window.isReleasedWhenClosed = false
                startOver(browser)
            }

            /// A new list, which starts at the top.
            func startOver(_ browser: Browser) {
                host = NSHostingView(rootView: SidebarList().environment(browser).environment(TabDragSession()))
                window.contentView = host
            }

            private func list() throws -> NSScrollView {
                func find(in view: NSView) -> NSScrollView? {
                    view as? NSScrollView ?? view.subviews.lazy.compactMap { find(in: $0) }.first
                }
                return try #require(find(in: host))
            }

            /// How far down the list is scrolled, once it has stopped moving:
            /// in `places`, or anywhere if they aren't reached in time.
            private func offset(in places: ClosedRange<CGFloat>? = nil) async throws -> CGFloat {
                var last = CGFloat.nan, still = 0
                let deadline = ContinuousClock.now + .seconds(places == nil ? 5 : 10)
                while still < 10 || places?.contains(last) == false, ContinuousClock.now < deadline {
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(30))
                    let now = try list().contentView.bounds.minY
                    still = now == last ? still + 1 : 0
                    last = now
                }
                return last
            }

            func expectAtTop(_ what: Comment, sourceLocation: SourceLocation = #_sourceLocation) async throws {
                let now = try await offset()
                #expect(now == 0, "\(what): at \(now)", sourceLocation: sourceLocation)
            }

            /// The list comes to rest with Today's last row, the `count`th, all in view.
            func expectLastRow(_ count: Int, of space: Space, _ what: Comment, sourceLocation: SourceLocation = #_sourceLocation) async throws {
                #expect(space.today.count == count, what, sourceLocation: sourceLocation)
                let bottom = SidebarLayout(pinned: space.pinned, today: space.today, splits: space.splits)
                    .elements().reduce(0) { $0 + $1.height }
                let places = bottom - window.frame.height ... bottom - SidebarLayout.rowHeight
                let now = try await offset(in: places)
                #expect(places.contains(now), "\(what): at \(now), not in \(places)", sourceLocation: sourceLocation)
            }
        }

        /// The tab in front opened in a split with `anchor`, in the row it had.
        private func expectSplit(of anchor: BrowserTab, in browser: Browser) throws {
            let opened = try #require(browser.selectedTab)
            #expect(browser.currentSpace.splits.map(\.tabIDs) == [[anchor.id, opened.id]])
            #expect(browser.sidebarStops(in: browser.currentSpace).count == 4)
        }

        @Test func openingATabKeepsTheNumbersOfTheOthers() throws {
            let ways: [(String, (Browser, BrowserTab, BrowserTab) throws -> Void)] = [
                ("⌘T", { browser, _, _ in browser.open(self.link, mode: .newTab) }),
                ("link from another app", { browser, _, _ in browser.openExternal(self.link) }),
                ("link in front", { browser, _, page in browser.openInNewTab(self.link, from: page, background: false) }),
                ("link behind", { browser, _, page in browser.openInNewTab(self.link, from: page, background: true) }),
                ("popup", { browser, _, page in
                    let popup = PageView(frame: .zero, configuration: .forTests)
                    browser.adopt(popup, openedBy: page, url: self.link, background: false)
                }),
                ("Peek kept", { browser, _, page in
                    browser.peek(self.link, from: page)
                    browser.keepPeek()
                }),
                ("Peek kept in a split", { browser, _, page in
                    browser.peek(self.link, from: page)
                    let front = try #require(browser.selectedTab)
                    browser.keepPeekInSplit()
                    try self.expectSplit(of: front, in: browser)
                }),
                ("split with a pinned tab", { browser, pinned, _ in
                    browser.openNewTabInSplit(self.link, beside: pinned)
                    try self.expectSplit(of: pinned, in: browser)
                }),
                ("Little Hop kept", { browser, _, _ in browser.keepLittle(browser.openLittle(self.link)) }),
                ("archived tab", { browser, _, _ in
                    browser.restore(ArchivedTab(url: self.link, title: "Link", archivedAt: .now, spaceID: browser.currentSpaceID))
                }),
                ("closed tab reopened", { browser, _, _ in
                    browser.close(browser.newTab(self.link))
                    browser.reopenClosed()
                }),
                ("pinned tab duplicated", { browser, pinned, _ in browser.duplicate(pinned) }),
            ]
            for (way, open) in ways {
                let (browser, pinned, today) = filled(3)
                defer { browser.library.teardownForTests() }
                let places = browser.sidebarStops(in: browser.currentSpace).map(\.place)
                #expect(places == [pinned.id] + today.map(\.id))
                try open(browser, pinned, today[1])
                #expect(browser.currentSpace.today.count == 4, "\(way)")
                #expect(browser.currentSpace.today.prefix(3) == today.map(\.id)[...], "\(way)")
                #expect(browser.sidebarStops(in: browser.currentSpace).map(\.place).prefix(4) == places[...], "\(way)")
                // ⌘3 is still the second of Today's.
                browser.selectTab(number: 3)
                #expect(browser.selectedTab?.id == today[1].id, "\(way)")
            }
        }

        /// A favorite's split has its row in Today, so its number moves there:
        /// first, or it would take one from each of Today's tabs.
        @Test func splittingAFavoriteKeepsTodaysNumbers() throws {
            let ways: [(String, (Browser) throws -> Void)] = [
                ("link in a split", { $0.openNewTabInSplit(self.link) }),
                ("popup in a split", { browser in
                    let popup = PageView(frame: .zero, configuration: .forTests)
                    browser.adoptInSplit(popup, openedBy: try #require(browser.selectedTab), url: self.link)
                }),
                ("Peek kept in a split", { browser in
                    browser.peek(self.link, from: try #require(browser.selectedTab))
                    browser.keepPeekInSplit()
                }),
                ("closed tab reopened in its split", { browser in
                    browser.close(browser.openNewTabInSplit(self.link))
                    browser.reopenClosed()
                }),
            ]
            for (way, open) in ways {
                let (browser, favorite, today) = filled(3)
                defer { browser.library.teardownForTests() }
                browser.currentSpace.pinned = []
                browser.currentSpace.favorites = [favorite.id]
                browser.select(favorite)
                try open(browser)
                #expect(browser.currentSpace.splits.first?.tabIDs.first == favorite.id, "\(way)")
                #expect(browser.sidebarStops(in: browser.currentSpace).map(\.place).dropFirst() == today.map(\.id)[...], "\(way)")
                browser.selectTab(number: 3)
                #expect(browser.selectedTab?.id == today[1].id, "\(way)")
            }
        }

        /// A favorite whose pane the new tab takes stays above Today with its
        /// own number, so the new tab goes last like any other.
        @Test func takingAFavoritesPaneKeepsTodaysNumbers() throws {
            let (browser, first, today) = filled(3)
            defer { browser.library.teardownForTests() }
            let second = browser.newTab(link)
            let space = browser.currentSpace
            space.pinned = []
            space.today = today.map(\.id)
            space.favorites = [first.id, second.id]
            browser.select(first)
            browser.openInSplit(second, beside: first)
            try #require(space.splits.map(\.tabIDs) == [[first.id, second.id]])
            let before = try #require(browser.sidebarStops(in: space).map(\.place).firstIndex(of: today[0].id))
            browser.openNewTabInSplit(link, placement: .replace(first.id))
            #expect(space.splits.first?.tabIDs.contains(first.id) == false)
            #expect(browser.sidebarStops(in: space).map(\.place).firstIndex(of: today[0].id) == before)
        }

        /// A window opened for a link has the tab before it has a sidebar.
        @Test func aNewSidebarStartsAtATabThatJustOpened() async throws {
            let (browser, _, _) = filled(40)
            defer { browser.library.teardownForTests() }
            _ = browser.newTab(link)
            let sidebar = Sidebar(browser)
            defer { sidebar.window.close() }
            try await sidebar.expectLastRow(41, of: browser.currentSpace, "opened before the sidebar")
        }

        /// The row makes its room at once: one that grew as it glided in would
        /// stop the scroll short, for good if nothing else moves.
        @Test func aNewRowIsAllInViewHoweverItMoves() async throws {
            defer {
                Motion.testReduceMotion = nil
                Motion.testLowPower = nil
            }
            for (motion, reduced, light) in [("Reduce Motion", true, false), ("Low Power Mode", false, true), ("in full", false, false)] {
                Motion.testReduceMotion = reduced
                Motion.testLowPower = light
                let (browser, _, _) = filled(40)
                defer { browser.library.teardownForTests() }
                let sidebar = Sidebar(browser)
                defer { sidebar.window.close() }
                browser.close(browser.newTab(link))
                try await sidebar.expectAtTop("start")
                browser.reopenClosed()
                try await sidebar.expectLastRow(41, of: browser.currentSpace, "\(motion)")
            }
        }

        /// In a list longer than the sidebar, a tab opened at the end is
        /// scrolled to, in front or behind; switching spaces or closing the
        /// last tab isn't a tab opening.
        @Test func theSidebarScrollsToANewTab() async throws {
            let (browser, _, today) = filled(40)
            defer { browser.library.teardownForTests() }
            let sidebar = Sidebar(browser)
            defer { sidebar.window.close() }
            try await sidebar.expectAtTop("start")
            browser.openInNewTab(link, from: today[0], background: true)
            try await sidebar.expectLastRow(41, of: browser.currentSpace, "opened behind")
            _ = browser.newTab(link)
            try await sidebar.expectLastRow(42, of: browser.currentSpace, "opened in front")

            browser.close(try #require(browser.selectedTab))
            sidebar.startOver(browser)
            try await sidebar.expectAtTop("a new list")
            browser.close(try #require(browser.currentSpace.today.last.flatMap { browser.tabs[$0] }))
            try await sidebar.expectAtTop("closed")
            let home = browser.currentSpace
            _ = browser.createSpace(name: "Other", tint: .green, profileID: home.profileID)
            try await sidebar.expectAtTop("other space")
            browser.switchToSpace(home)
            try await sidebar.expectAtTop("back from the other space")

            // Closed and brought back, it has the id it had before.
            browser.reopenClosed()
            try await sidebar.expectLastRow(41, of: home, "reopened")
            // Brought back from another space, which it leaves for its own.
            sidebar.startOver(browser)
            browser.switchToSpace(try #require(browser.spaces.last))
            try await sidebar.expectAtTop("other space again")
            browser.restore(ArchivedTab(url: link, title: "Link", archivedAt: .now, spaceID: home.id))
            #expect(browser.currentSpaceID == home.id)
            try await sidebar.expectLastRow(42, of: home, "restored from the archive")
        }
    }
}
