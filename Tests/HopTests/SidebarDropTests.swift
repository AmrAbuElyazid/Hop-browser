import AppKit
import SwiftUI
import Testing
@testable import Hop

extension AllTests {
    /// Links and files dropped on the sidebar, and favorites carried over its list.
    @MainActor @Suite(.serialized) struct SidebarDropTests {
        init() { _ = Scratch.folder }

        private let page = URL(string: "about:blank#page")!

        /// A file in the tests' own folder.
        private func file(_ name: String) throws -> URL {
            let url = Scratch.folder.appendingPathComponent(name)
            try Data("x".utf8).write(to: url)
            return url
        }

        // MARK: What's taken

        @Test func onlyWebAddressesAreTakenAsLinks() throws {
            for address in ["https://example.com/a?b#c", "http://localhost:8080/", "HTTPS://EXAMPLE.COM/"] {
                #expect(SidebarDrop.opens(try #require(URL(string: address)), fromHop: true), "\(address)")
            }
            for address in ["javascript:alert(1)", "JavaScript:alert(1)", "data:text/html,hi", "blob:https://example.com/1",
                            "about:blank", "mailto:a@example.com", "vscode://file/a", "zoommtg://zoom.us/join", "ftp://example.com/",
                            "https:", "https:///path", "example.com"] {
                #expect(!SidebarDrop.opens(try #require(URL(string: address)), fromHop: false), "\(address)")
            }
        }

        @Test func onlyFilesHopShowsAreTaken() throws {
            for name in ["a.html", "a.xhtml", "a.pdf", "a.png", "a.svg", "a.txt", "a.md", "a.json", "a.xml", "a.sh",
                         "a.jpg", "a.gif", "a.webp", "a.heic", "a.avif", "a.mp4", "a.m4v", "a.mov", "a.webm", "a.mp3", "a.m4a", "a.wav", "a.flac"] {
                #expect(SidebarDrop.opens(try file(name), fromHop: false), "\(name)")
            }
            for name in ["a.zip", "a.dmg", "a.docx", "a.webarchive", "a.webloc", "a.rtf",
                         "a.psd", "a.dng", "a.icns", "a.ai", "a.wmv", "a.mkv", "a.caf", "a.mid"] {
                #expect(!SidebarDrop.opens(try file(name), fromHop: false), "\(name)")
            }
            let folder = Scratch.folder.appendingPathComponent("folder.html", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            #expect(!SidebarDrop.opens(folder, fromHop: false))
            #expect(!SidebarDrop.opens(Scratch.folder.appendingPathComponent("missing.html"), fromHop: false))
        }

        /// A page can put any address in a drag that starts in it.
        @Test func aPageCantHandOverAFile() throws {
            #expect(!SidebarDrop.opens(try file("mine.html"), fromHop: true))
        }

        /// Finder names a file by its number on the disk, not its path.
        @Test func aFileFromFinderKeepsItsPath() throws {
            let file = try file("finder.html")
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            let reference = try #require((file as NSURL).fileReferenceURL())
            pasteboard.writeObjects([reference as NSURL])
            #expect(SidebarDrop.urls(on: pasteboard, fromHop: false).map(\.lastPathComponent) == ["finder.html"])
        }

        // MARK: Where it lands

        @Test func droppedTabsLandTogetherInOrder() throws {
            let browser = Scratch.browser()
            let old = browser.newTab(page)
            let more = (1...3).map { URL(string: "about:blank#\($0)")! }
            browser.openDropped(more, at: .after(old.id))
            #expect(browser.currentSpace.today.compactMap { browser.tabs[$0]?.url } == [page] + more)
            #expect(browser.selectedTab?.url == more[0])
        }

        /// They count as opened: closing the one in front shows the next, not an empty window.
        @Test func closingADroppedTabShowsTheNextOne() throws {
            let browser = Scratch.browser()
            let more = (1...3).map { URL(string: "about:blank#\($0)")! }
            browser.openDropped(more, at: .todayStart)
            for url in more {
                #expect(browser.selectedTab?.url == url)
                if let tab = browser.selectedTab { browser.close(tab) }
            }
        }

        /// The pointer can still move between Escape and the drag's end.
        @Test func aDragCalledOffAimsAtNothing() {
            let session = TabDragSession()
            let dot = UUID()
            session.sidebarFrame = CGRect(x: 0, y: 0, width: 240, height: 600)
            session.spaceDots = [dot: CGRect(x: 100, y: 560, width: 18, height: 18)]
            session.begin(.tab(UUID()), at: CGPoint(x: 109, y: 569))
            #expect(session.aimAtSpaces(excluding: UUID()) == dot)
            session.cancel()
            session.aimAtSpaces(excluding: UUID())
            #expect(session.spaceTarget == nil)
        }

        @Test func droppedOnAFolderTheyGoInAtItsEndAndItStaysClosed() throws {
            let browser = Scratch.browser()
            let folder = Folder(name: "F", isOpen: false, children: [.tab(browser.newTab(page).id)])
            browser.currentSpace.today = []
            browser.currentSpace.pinned = [.folder(folder)]
            let more = (1...2).map { URL(string: "about:blank#\($0)")! }
            browser.openDropped(more, at: .into(folder.id))
            guard case .folder(let after)? = browser.currentSpace.pinned.node(folder.id) else {
                Issue.record("the folder went")
                return
            }
            #expect(after.children.tabIDs.compactMap { browser.tabs[$0]?.url } == [page] + more)
            #expect(!after.isOpen)
            #expect(browser.currentSpace.today.isEmpty)
            #expect(after.children.tabIDs.compactMap { browser.tabs[$0]?.pinnedURL }.suffix(2) == more[...])
        }

        // MARK: Over the list

        /// The sidebar's list in a window of its own, never shown.
        private func withList(_ browser: Browser, _ body: (TabDragSession, NSWindow) throws -> Void) async throws {
            let session = TabDragSession()
            let frame = CGRect(x: 0, y: 0, width: 240, height: 600)
            session.sidebarFrame = frame
            let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: SidebarList().environment(browser).environment(session)
                .frame(width: frame.width, height: frame.height))
            defer { window.close() }
            let deadline = ContinuousClock.now + .seconds(5)
            while session.list?.frame.height != frame.height, ContinuousClock.now < deadline {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(session.list?.frame.height == frame.height)
            try body(session, window)
        }

        /// The middle of Today's first row, with nothing pinned, in points from the window's top.
        private let firstRow = SidebarElement.header.height + SidebarElement.emptyPinned(highlighted: false).height
            + SidebarElement.divider.height + SidebarElement.newTab.height + SidebarLayout.rowHeight / 2

        @Test func aLinkLetGoOverTheListOpensThere() async throws {
            let browser = Scratch.browser()
            let old = browser.newTab(page)
            let link = URL(string: "http://127.0.0.1:9/link")!
            try await withList(browser) { session, window in
                let drag = DebugDrag([link], in: window, from: NSObject())
                drag.move(to: NSPoint(x: 100, y: 600 - firstRow - 10))
                #expect(drag.operation == .copy)
                #expect(browser.sidebarDragging)
                #expect(drag.drop())
                #expect(!browser.sidebarDragging)
                #expect(browser.currentSpace.today.compactMap { browser.tabs[$0]?.url } == [old.url, link])
            }
        }

        @Test func whatHopDoesntOpenLeavesTheListAlone() async throws {
            let browser = Scratch.browser()
            browser.newTab(page)
            let mine = try file("own.html")
            try await withList(browser) { session, window in
                for (url, source) in [(URL(string: "javascript:alert(1)")!, nil), (URL(string: "vscode://file/a")!, nil),
                                      (mine, NSObject())] as [(URL, NSObject?)] {
                    let drag = DebugDrag([url], in: window, from: source)
                    drag.move(to: NSPoint(x: 100, y: 600 - firstRow))
                    #expect(drag.operation.isEmpty)
                    #expect(!browser.sidebarDragging)
                    #expect(!drag.drop())
                }
                #expect(browser.tabs.count == 1)
            }
        }

        @Test func carriedOffAgainALinkOpensNothing() async throws {
            let browser = Scratch.browser()
            browser.newTab(page)
            try await withList(browser) { session, window in
                let drag = DebugDrag([URL(string: "https://example.com/")!], in: window)
                drag.move(to: NSPoint(x: 100, y: 600 - firstRow))
                #expect(browser.sidebarDragging)
                drag.move(to: NSPoint(x: 900, y: 300))
                #expect(!browser.sidebarDragging)
                #expect(!drag.drop())
                #expect(browser.tabs.count == 1)
            }
        }

        /// Coming from the page's side, there's no room left to move right.
        @Test func aLinkUnderAnOpenFolderGoesInOnTheRightAndAfterItOnTheLeft() async throws {
            let browser = Scratch.browser()
            let child = browser.newTab(page)
            let folder = Folder(name: "F", isOpen: true, children: [.tab(child.id)])
            browser.currentSpace.today = []
            browser.currentSpace.pinned = [.folder(folder)]
            let underChild = SidebarElement.header.height + 2 * SidebarLayout.rowHeight - 2
            try await withList(browser) { session, _ in
                let area = try #require(session.list?.area)
                for (x, target) in [(200, .after(child.id)), (40, .after(folder.id))] as [(CGFloat, DropTarget)] {
                    #expect(area.visit(nil, CGPoint(x: 235, y: underChild)))
                    #expect(area.visit(nil, CGPoint(x: x, y: underChild)))
                    #expect(area.land() == target)
                }
            }
        }

        /// macOS keeps key presses from the app while a drag is on, so the drag looks for Escape itself.
        @Test func escapeHeldDownCallsOffADrag() async throws {
            var looks = 0, isDown = false
            TabDragSession.debugEscapeKey = {
                looks += 1
                return isDown
            }
            defer { TabDragSession.debugEscapeKey = nil }
            let session = TabDragSession()
            session.begin(.favorite(UUID()), at: .zero)
            let deadline = ContinuousClock.now + .seconds(5)
            while looks < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(session.isActive)
            isDown = true
            while session.isActive, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(!session.isActive)
            #expect(session.cancels == 1)
        }

        /// Let go before the drag next looks, or before the views hear it was called off.
        @Test func escapeJustBeforeLettingGoCallsItOffToo() {
            var isDown = false
            TabDragSession.debugEscapeKey = { isDown }
            defer { TabDragSession.debugEscapeKey = nil }
            let session = TabDragSession()
            session.begin(.favorite(UUID()), at: .zero)
            #expect(!session.wasCalledOff())
            isDown = true
            #expect(session.wasCalledOff())
            isDown = false
            #expect(session.wasCalledOff())
            #expect(session.cancels == 1)
        }

        /// Over the bar at the bottom, a favorite that misses a space stays one.
        @Test func aFavoriteBelowTheListLandsNowhere() async throws {
            let browser = Scratch.browser()
            let favorite = browser.newTab(page)
            browser.addToFavorites(favorite)
            try await withList(browser) { session, _ in
                session.sidebarFrame.size.height += 60
                session.begin(.favorite(favorite.id), at: .zero)
                let area = try #require(session.list?.area)
                #expect(area.visit(favorite.id, CGPoint(x: 100, y: 590)))
                #expect(!area.visit(favorite.id, CGPoint(x: 100, y: 630)))
                #expect(area.land() == nil)
                session.end()
            }
        }

        @Test func aFavoriteOverTheListLandsInItsSlot() async throws {
            let browser = Scratch.browser()
            let old = browser.newTab(page)
            let favorite = browser.newTab(URL(string: "about:blank#favorite")!)
            browser.addToFavorites(favorite)
            try await withList(browser) { session, _ in
                session.begin(.favorite(favorite.id), at: .zero)
                let area = try #require(session.list?.area)
                #expect(area.visit(favorite.id, CGPoint(x: 100, y: firstRow + 10)))
                let slot = area.land()
                #expect(slot == .after(old.id))
                browser.move(favorite.id, to: try #require(slot))
                #expect(browser.currentFavorites.isEmpty)
                #expect(browser.currentSpace.today == [old.id, favorite.id])
                #expect(favorite.pinnedURL == nil)
                // Let go, nothing more lands.
                #expect(area.land() == nil)
                session.end()
            }
        }
    }
}
