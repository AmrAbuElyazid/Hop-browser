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
        func top(_ index: Int) -> CGFloat { SidebarElement.header.height + CGFloat(index) * SidebarLayout.rowHeight }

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
            let todayTop = top(3) + SidebarElement.divider.height + SidebarElement.newTab.height
            #expect(rest.placement(y: todayTop + 5, depthHint: 0, isFolder: false).target == .todayStart)
            #expect(rest.placement(y: todayTop + 40, depthHint: 0, isFolder: false).target == .after(t1))
        }

        @Test func aGapStaysPutAndMovesTheRowsBelowIt() {
            let rest = layout(hiding: t1)
            let h = SidebarLayout.rowHeight
            let beforeFolder = rest.placement(y: top(1), depthHint: 0, isFolder: false)
            for fraction in [0.01, 0.5, 0.99] {
                let point = top(1) + fraction * h
                #expect(rest.placement(y: point, depthHint: 0, isFolder: false, current: beforeFolder) == beforeFolder)
            }
            #expect(rest.placement(y: top(2) + h / 2, depthHint: 0, isFolder: false, current: beforeFolder) == .into(f))
            let todayStart = top(5) + SidebarElement.divider.height + SidebarElement.newTab.height
            #expect(rest.placement(y: todayStart + h / 2, depthHint: 0, isFolder: false, current: beforeFolder).target == .todayStart)
            #expect(rest.placement(y: todayStart + h / 2 + 1, depthHint: 0, isFolder: false, current: beforeFolder).target == .after(t2))
            let gap = rest.placement(y: todayStart - h, depthHint: 0, isFolder: false)
            #expect(rest.placement(y: todayStart, depthHint: 0, isFolder: false, current: gap) == gap)
        }

        // MARK: Splits as one row

        @Test func todaySplitOfTwoIsOneRowAtItsFirstTab() {
            let t3 = UUID()
            let split = SplitRecord(tabIDs: [t2, t3])
            let rows = SidebarLayout(pinned: tree, today: [t1, t2, t3], splits: [split]).today
            #expect(rows.map(\.id) == [t1, t2])
            #expect(rows[1].splitID == split.id)
            #expect(rows[1].splitTabIDs == [t2, t3])
            #expect(!rows[0].isSplit)
        }

        @Test func todaySplitOfThreeKeepsPaneOrder() {
            let t3 = UUID()
            // Panes t3 | t1 | t2: the row sits at t1 (first in Today) and lists panes in order.
            let split = SplitRecord(tabIDs: [t3, t1, t2])
            let rows = SidebarLayout(pinned: tree, today: [t1, t2, t3], splits: [split]).today
            #expect(rows.map(\.id) == [t1])
            #expect(rows[0].splitTabIDs == [t3, t1, t2])
        }

        @Test func pinnedSplitSitsAtItsFirstPinnedTabInTreeOrder() {
            // b is inside the folder, a above it: a hosts, b has no row of its own.
            let split = SplitRecord(tabIDs: [b, a])
            let rows = SidebarLayout(pinned: tree, today: [t1, t2], splits: [split]).pinned
            #expect(rows.map(\.id) == [a, f, c])
            #expect(rows[0].splitID == split.id)
            #expect(rows[0].splitTabIDs == [b, a])
            #expect(rows[0].depth == 0)
        }

        @Test func mixedSplitIsHostedInPinnedAndBorrowsItsTodayTab() {
            let split = SplitRecord(tabIDs: [t1, b])
            let layout = SidebarLayout(pinned: tree, today: [t1, t2], splits: [split])
            #expect(layout.pinned.map(\.id) == [a, f, b, c])
            #expect(layout.pinned[2].splitTabIDs == [t1, b])
            #expect(layout.pinned[2].depth == 1)
            #expect(layout.pinned[2].parent == f)
            #expect(layout.today.map(\.id) == [t2])
        }

        @Test func collapsedFolderHostFallsBackToVisibleMember() {
            let closedTree: [PinnedNode] = [.tab(a), .folder(Folder(id: f, name: "F", isOpen: false, children: [.tab(b), .tab(c)]))]
            // Mixed split: b is inside closed folder F, t1 is in Today -> falls back to t1 so nothing vanishes.
            let mixed = SplitRecord(tabIDs: [b, t1])
            let layout = SidebarLayout(pinned: closedTree, today: [t1, t2], splits: [mixed])
            #expect(layout.pinned.map(\.id) == [a, f])
            #expect(layout.today.map(\.id) == [t1, t2])
            #expect(layout.today[0].splitID == mixed.id)
            #expect(layout.today[0].splitTabIDs == [b, t1])
            let visible = layout.selectionSlot(in: layout.elements(), selectedTabID: b, visibleSplitID: mixed.id)
            #expect(visible == SelectionSlot(top: top(2) + SidebarElement.divider.height + SidebarElement.newTab.height,
                                             height: SidebarLayout.rowHeight - 1))
            // All-pinned split tucked inside a closed folder stays inside it without leaking rows.
            let insideClosed = SplitRecord(tabIDs: [b, c])
            let hiddenLayout = SidebarLayout(pinned: closedTree, today: [t1, t2], splits: [insideClosed])
            #expect(hiddenLayout.pinned.map(\.id) == [a, f])
            #expect(hiddenLayout.today.map(\.id) == [t1, t2])
            #expect(hiddenLayout.today.allSatisfy { !$0.isSplit })
            let hidden = hiddenLayout.selectionSlot(in: hiddenLayout.elements(), selectedTabID: c, visibleSplitID: insideClosed.id)
            #expect(hidden == SelectionSlot(top: top(1), height: SidebarLayout.rowHeight - 1, folderID: f))
        }

        @Test func compactThreePaneSegmentHitTestingMatchesExpandedLayout() {
            // 240pt row, depth 0, 3 panes with middle segment (index 1) expanded:
            // leading=2, trailing=4 -> usable=234; collapsed=28, expanded=234-56-2=176.
            #expect(SplitRow.segment(at: 12, width: 240, depth: 0, count: 3, expandedIndex: 1) == 0)
            #expect(SplitRow.segment(at: 100, width: 240, depth: 0, count: 3, expandedIndex: 1) == 1)
            #expect(SplitRow.segment(at: 225, width: 240, depth: 0, count: 3, expandedIndex: 1) == 2)
        }

        @Test func splitWithAMissingTabIsJustATab() {
            let gone = UUID()
            let split = SplitRecord(tabIDs: [t1, gone])
            let rows = SidebarLayout(pinned: tree, today: [t1, t2], splits: [split]) { $0 != gone }.today
            #expect(rows.map(\.id) == [t1, t2])
            #expect(rows.allSatisfy { !$0.isSplit })
        }

        @Test func aSplitRowIsPickedAndDraggedLikeATab() {
            let split = SplitRecord(tabIDs: [t1, t2])
            let full = SidebarLayout(pinned: tree, today: [t1, t2], splits: [split])
            // Today starts below the header, the four pinned rows, the divider and New Tab.
            let todayTop = top(4) + SidebarElement.divider.height + SidebarElement.newTab.height
            let picked = full.row(at: todayTop + 10)
            #expect(picked?.row.splitID == split.id)
            #expect(picked?.row.id == t1)
            // Lifted, the whole split leaves the list...
            let lifted = SidebarLayout(pinned: tree, today: [t1, t2], splits: [split], hiding: t1)
            #expect(lifted.today.isEmpty)
            // ...and lands where a tab would: above A, or inside the folder.
            #expect(lifted.placement(y: top(0) + 4, depthHint: 0, isFolder: false).target == .before(a))
            #expect(lifted.placement(y: top(1) + 15, depthHint: 0, isFolder: false) == .into(f))
        }

        // MARK: Drop zones over the pages

        let content = CGRect(x: 264, y: 8, width: 1008, height: 800)
        let p0 = UUID(), p1 = UUID(), p2 = UUID(), dragged = UUID()

        func zones(_ ids: [UUID]) -> SplitDropZones {
            let widths = SplitRecord.normalizedWidths(nil, count: ids.count)
            let frames = PaneGeometry.frames(widths: widths, in: content)
            return SplitDropZones(content: content, panes: zip(ids, frames).map { SplitDropZones.Pane(id: $0, frame: $1) })
        }

        func at(_ x: CGFloat) -> CGPoint { CGPoint(x: x, y: 300) }

        @Test func onePageSplitsByHalfPastADeadzone() {
            let one = zones([p0])
            #expect(one.target(at: at(content.minX + 10), dragging: dragged) == nil)
            #expect(one.target(at: at(content.minX + 200), dragging: dragged) == .insert(index: 0))
            #expect(one.target(at: at(content.maxX - 200), dragging: dragged) == .insert(index: 1))
            // The page alone, onto itself; or something that isn't a tab.
            #expect(one.target(at: at(content.maxX - 200), dragging: p0) == nil)
            #expect(one.target(at: at(content.maxX - 200), dragging: nil) == nil)
            #expect(one.target(at: CGPoint(x: content.midX, y: content.maxY + 5), dragging: dragged) == nil)
        }

        @Test func twoPanesHaveEdgesABandAndBodies() {
            // Panes 264…764 and 772…1272; the gap's middle is 768.
            let two = zones([p0, p1])
            #expect(two.target(at: at(content.minX + 50), dragging: dragged) == .insert(index: 0))
            #expect(two.target(at: at(464), dragging: dragged) == .replace(p0))
            #expect(two.target(at: at(768), dragging: dragged) == .insert(index: 1))
            #expect(two.target(at: at(1000), dragging: dragged) == .replace(p1))
            #expect(two.target(at: at(content.maxX - 20), dragging: dragged) == .insert(index: 2))
            #expect(two.label(for: .insert(index: 0)) == "Split Left")
            #expect(two.label(for: .insert(index: 1)) == "Insert Here")
            #expect(two.label(for: .insert(index: 2)) == "Split Right")
            #expect(two.label(for: .replace(p0)) == "Replace")
        }

        @Test func aPaneNeverTargetsItsOwnPlace() {
            let two = zones([p0, p1])
            #expect(two.target(at: at(464), dragging: p0) == nil)
            #expect(two.target(at: at(768), dragging: p0) == nil)
            #expect(two.target(at: at(content.minX + 50), dragging: p0) == nil)
            #expect(two.target(at: at(content.maxX - 20), dragging: p0) == .insert(index: 2))
            #expect(two.target(at: at(1000), dragging: p0) == .replace(p1))
        }

        @Test func aFullSplitOnlyReplaces() {
            let three = zones([p0, p1, p2])
            let frames = three.panes.map(\.frame)
            #expect(three.target(at: at(content.minX + 30), dragging: dragged) == .replace(p0))
            #expect(three.target(at: at(frames[1].midX), dragging: dragged) == .replace(p1))
            #expect(three.target(at: at((frames[0].maxX + frames[1].minX) / 2 - 1), dragging: dragged) == .replace(p0))
            #expect(three.target(at: at(content.maxX - 10), dragging: dragged) == .replace(p2))
        }

        @Test func previewsShowWhereThePageWouldGo() {
            let one = zones([p0])
            #expect(one.previewRect(for: .insert(index: 0))?.minX == content.minX)
            #expect(one.previewRect(for: .insert(index: 1))?.maxX == content.maxX)
            let two = zones([p0, p1])
            #expect(two.previewRect(for: .replace(p1)) == two.panes[1].frame)
            let middle = two.previewRect(for: .insert(index: 1))
            #expect(middle.map { abs($0.midX - content.midX) < 1 } == true)
        }

        @Test func peerSitesShareARegistrableName() {
            #expect(Browser.site(of: "mail.google.com") == "google.com")
            #expect(Browser.site(of: "news.bbc.co.uk") == "bbc.co.uk")
            #expect(Browser.site(of: "github.com") == "github.com")
        }

        // MARK: Selection pill & highlight math

        @Test func selectionSlotTracksRowsSplitsAndDragGaps() {
            let list = layout()
            let elements = list.elements()
            // Top-level tab `a` is pinned row 0.
            let slotA = list.selectionSlot(in: elements, selectedTabID: a, visibleSplitID: nil)
            #expect(slotA == SelectionSlot(top: top(0), height: SidebarLayout.rowHeight - 1))

            // Nested tab `b` is pinned row 2 (after a, f).
            let slotB = list.selectionSlot(in: elements, selectedTabID: b, visibleSplitID: nil)
            #expect(slotB == SelectionSlot(top: top(2), height: SidebarLayout.rowHeight - 1))

            // A folder ID on its own isn't a selected tab.
            #expect(list.selectionSlot(in: elements, selectedTabID: f, visibleSplitID: nil) == nil)

            // Split row matches by visibleSplitID, never by host tab ID alone when split isn't visible.
            let split = SplitRecord(tabIDs: [t1, t2])
            let pair = SidebarLayout(pinned: tree, today: [t1, t2], splits: [split])
            let expectedSplitTop = top(4) + SidebarElement.divider.height + SidebarElement.newTab.height
            #expect(pair.selectionSlot(in: pair.elements(), selectedTabID: t1, visibleSplitID: nil) == nil)
            #expect(pair.selectionSlot(in: pair.elements(), selectedTabID: t2, visibleSplitID: split.id)
                    == SelectionSlot(top: expectedSplitTop, height: SidebarLayout.rowHeight - 1))

            // Row hidden by an active drag returns nil.
            let hidingA = layout(hiding: a)
            #expect(hidingA.selectionSlot(in: hidingA.elements(), selectedTabID: a, visibleSplitID: nil) == nil)

            // Inserting a drag gap above row `b` shifts its slot down by one rowHeight.
            let withGap = list.elements(gap: SidebarGap(section: .pinned, index: 0, depth: 0))
            let shiftedB = list.selectionSlot(in: withGap, selectedTabID: b, visibleSplitID: nil)
            #expect(shiftedB == SelectionSlot(top: top(2) + SidebarLayout.rowHeight, height: SidebarLayout.rowHeight - 1))
        }

        @Test func selectionFollowsTheVisibleAncestorOfAHiddenTab() {
            let inner = Folder(name: "Inner", isOpen: false, children: [.tab(b)])
            var outer = Folder(name: "Outer", children: [.tab(a), .folder(inner)])
            let open = SidebarLayout(pinned: [.folder(outer)], today: [t1])
            let gap = SidebarGap(section: .pinned, index: 0, depth: 0)
            let nested = open.selectionSlot(in: open.elements(gap: gap), selectedTabID: b, visibleSplitID: nil)
            #expect(nested == SelectionSlot(top: top(3), height: SidebarLayout.rowHeight - 1, folderID: inner.id))

            outer.isOpen = false
            let closed = SidebarLayout(pinned: [.folder(outer)], today: [t1])
            let elements = closed.elements()
            let selected = closed.selectionSlot(in: elements, selectedTabID: b, visibleSplitID: nil)
            #expect(selected == SelectionSlot(top: top(0), height: SidebarLayout.rowHeight - 1, folderID: outer.id))
            #expect(closed.selectionSlot(in: elements, selectedTabID: t1, visibleSplitID: nil)?.folderID == nil)
            #expect(closed.selectionSlot(in: elements, selectedTabID: nil, visibleSplitID: nil) == nil)
            #expect(closed.selectionSlot(in: elements, selectedTabID: c, visibleSplitID: nil) == nil)

            let lifted = SidebarLayout(pinned: [.folder(outer)], today: [t1], hiding: outer.id)
            #expect(lifted.selectionSlot(in: lifted.elements(), selectedTabID: b, visibleSplitID: nil) == nil)
        }

        @Test func highlightMathOffsetsMatchSwitcherAndCommandBar() {
            // Switcher: 32pt rows, 2pt spacing, no inset, windowed start.
            #expect(HighlightMath.offset(index: 0, start: 0, row: 32, spacing: 2) == 0)
            #expect(HighlightMath.offset(index: 3, start: 0, row: 32, spacing: 2) == 102)
            #expect(HighlightMath.offset(index: 7, start: 3, row: 32, spacing: 2) == 136)

            // Command bar: 46pt rows, 2pt spacing, 6pt inset.
            #expect(HighlightMath.offset(index: 0, row: CommandRow.height, spacing: 2, inset: 6) == 6)
            #expect(HighlightMath.offset(index: 4, row: CommandRow.height, spacing: 2, inset: 6) == 198)
        }
    }
}
