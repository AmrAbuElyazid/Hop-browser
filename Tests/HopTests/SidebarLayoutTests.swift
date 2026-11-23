import Foundation
import Testing
@testable import Hop

extension AllTests {
    /// Where a dragged row lands, from the layout model alone.
    @Suite struct SidebarLayoutTests {
        // pinned: A | [F] | >B | >C ; today: T1 | T2
        let a = UUID(), f = UUID(), b = UUID(), c = UUID(), t1 = UUID(), t2 = UUID()

        var tree: [PinnedNode] {
            [.tab(a), .folder(Folder(id: f, name: "F", isOpen: true, children: [.tab(b), .tab(c)]))]
        }

        func layout(hiding: UUID? = nil) -> SidebarLayout {
            SidebarLayout(pinned: tree, today: [t1, t2], hiding: hiding)
        }

        /// The top of row `index` in the pinned list, with nothing hidden.
        func top(_ index: Int) -> CGFloat { 28 + CGFloat(index) * SidebarLayout.rowHeight }

        @Test func rowsFlattenWithDepths() {
            let rows = layout().pinned
            #expect(rows.map(\.id) == [a, f, b, c])
            #expect(rows.map(\.depth) == [0, 0, 1, 1])
            #expect(rows[2].parent == f)
        }

        @Test func hidingTakesTheSubtree() {
            #expect(layout(hiding: f).pinned.map(\.id) == [a])
        }

        @Test func middleOfAFolderGoesInside() {
            let placement = layout(hiding: t1).placement(y: top(1) + 15, depthHint: 0, isFolder: false)
            #expect(placement == .into(f))
        }

        @Test func overARowsUpperHalfGoesBeforeIt() {
            // Dragging T1 over B's upper part (rest layout, no slot shown yet).
            let placement = layout(hiding: t1).placement(y: top(2) + 4, depthHint: 0, isFolder: false)
            #expect(placement.target == .before(b))
        }

        @Test func endOfAFolderTakesTheDepthAskedFor() {
            let rest = layout(hiding: t1)
            let pastC = top(3) + 22   // C's lower part: past the middle of the last pinned row
            #expect(rest.placement(y: pastC, depthHint: 0, isFolder: false).target == .after(f))
            #expect(rest.placement(y: pastC, depthHint: 1, isFolder: false).target == .after(c))
        }

        @Test func foldersNeverLandInToday() {
            let placement = layout(hiding: f).placement(y: 1000, depthHint: 0, isFolder: true)
            if case .gap(let gap, _) = placement { #expect(gap.section == .pinned) } else { Issue.record("expected a slot") }
        }

        @Test func belowTheDividerIsToday() {
            let rest = layout(hiding: a)
            let todayTop = 28 + 3 * SidebarLayout.rowHeight + 18 + SidebarLayout.rowHeight
            #expect(rest.placement(y: todayTop + 5, depthHint: 0, isFolder: false).target == .todayStart)
            #expect(rest.placement(y: todayTop + 40, depthHint: 0, isFolder: false).target == .after(t1))
        }

        @Test func peerSitesShareARegistrableName() {
            #expect(Browser.site(of: "mail.google.com") == "google.com")
            #expect(Browser.site(of: "news.bbc.co.uk") == "bbc.co.uk")
            #expect(Browser.site(of: "github.com") == "github.com")
        }
    }
}
