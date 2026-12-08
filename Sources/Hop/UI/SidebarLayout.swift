import CoreGraphics
import Foundation

/// A tab, folder or split as the sidebar lists it.
struct SidebarRow: Equatable {
    enum Section { case pinned, today }
    /// The tab or folder; for a split, its host tab, so drops next to it
    /// stay about tabs.
    let id: UUID
    let isFolder: Bool
    let isOpen: Bool
    let depth: Int
    /// The folder it's in; nil at the top level and in Today.
    let parent: UUID?
    let section: Section
    /// A split shown as one row: its id and its tabs in pane order.
    var splitID: UUID? = nil
    var splitTabIDs: [UUID] = []

    var isSplit: Bool { splitID != nil }
}

/// Where the dragged row would go, shown as an empty slot in the list.
struct SidebarGap: Equatable {
    let section: SidebarRow.Section
    /// Position among that section's rows (not counting the one being dragged).
    let index: Int
    let depth: Int
}

/// What letting go of a dragged row would do.
enum SidebarPlacement: Equatable {
    case gap(SidebarGap, DropTarget)
    /// Onto a folder: in at the end.
    case into(UUID)
    /// The pinned area while it has nothing in it.
    case emptyPinned

    var target: DropTarget {
        switch self {
        case .gap(_, let target): target
        case .into(let id): .into(id)
        case .emptyPinned: .pinnedEnd
        }
    }

    var gap: SidebarGap? {
        if case .gap(let gap, _) = self { gap } else { nil }
    }
}

/// The vertical slot of the selected sidebar row, used to glide one
/// `SelectionPill` behind the rows without per-row geometry readers.
struct SelectionSlot: Equatable {
    let top: CGFloat
    let height: CGFloat
}

/// Shared vertical offset arithmetic for gliding highlight pills in uniform-row
/// lists (⌃Tab switcher and Command Bar).
enum HighlightMath {
    static func offset(index: Int, start: Int = 0, row: CGFloat, spacing: CGFloat, inset: CGFloat = 0) -> CGFloat {
        inset + CGFloat(index - start) * (row + spacing)
    }
}

/// One thing in the sidebar's list. Each has a fixed height, so a drag can
/// work out what's under the pointer from the model alone, without
/// measuring views that are moving out of its way.
enum SidebarElement: Identifiable, Equatable {
    case header
    case emptyPinned(highlighted: Bool)
    case row(SidebarRow)
    case gap(depth: Int)
    case divider
    case newTab

    var id: String {
        switch self {
        case .header: "header"
        case .emptyPinned: "empty"
        case .row(let row): row.splitID.map { "split:" + $0.uuidString } ?? row.id.uuidString
        case .gap: "gap"
        case .divider: "divider"
        case .newTab: "newtab"
        }
    }

    var height: CGFloat {
        switch self {
        case .header: 28
        case .emptyPinned: 34
        case .row, .gap, .newTab: SidebarLayout.rowHeight
        case .divider: 18
        }
    }
}

/// A space's pinned tree and Today list, flattened to rows the way the
/// sidebar shows them, and the rules for dropping a dragged row among them.
struct SidebarLayout {
    /// A row and the 1pt below it.
    static let rowHeight: CGFloat = 31
    static let indent: CGFloat = 14
    static let coordinateSpace = "sidebar-list"

    let pinned: [SidebarRow]
    let today: [SidebarRow]

    /// The member whose sidebar slot hosts a split row: the first *visible*
    /// pinned member (never one hidden inside a closed folder), else the first
    /// Today member. Favorites never host a row (Favorite+Favorite splits keep
    /// badges on their tiles instead).
    static func hostTabID(for members: [UUID], pinned tree: [PinnedNode], today ids: [UUID]) -> UUID? {
        let set = Set(members)
        return tree.visibleTabIDs.first(where: set.contains) ?? ids.first(where: set.contains)
    }

    /// `splits`: each shows as one row where its host tab is (its first
    /// visible pinned tab in tree order, else its first Today tab), and its
    /// other tabs, Today ones it borrows included, have no row of their own.
    /// `hiding`: the row being dragged, left out with everything inside it
    /// (for a split, its host's id).
    init(pinned tree: [PinnedNode], today ids: [UUID], splits: [SplitRecord] = [], hiding hidden: UUID? = nil,
         exists: (UUID) -> Bool = { _ in true }) {
        // Which split each tab is in, and the host showing it.
        var splitOf: [UUID: SplitRecord] = [:]
        var hosts: [UUID: (split: SplitRecord, tabs: [UUID])] = [:]
        let visiblePinned = tree.visibleTabIDs
        for split in splits {
            let members = split.tabIDs.filter(exists)
            guard members.count >= 2 else { continue }
            let set = Set(members)
            guard let host = visiblePinned.first(where: set.contains) ?? ids.first(where: set.contains) else { continue }
            hosts[host] = (split, members)
            for id in members { splitOf[id] = split }
        }
        /// A tab's row: a split's where it hosts one, none where it's in one
        /// it doesn't host, else its own.
        func row(for id: UUID, depth: Int, parent: UUID?, section: SidebarRow.Section) -> SidebarRow? {
            if let hosted = hosts[id] {
                return SidebarRow(id: id, isFolder: false, isOpen: false, depth: depth, parent: parent, section: section,
                                  splitID: hosted.split.id, splitTabIDs: hosted.tabs)
            }
            guard splitOf[id] == nil else { return nil }
            return SidebarRow(id: id, isFolder: false, isOpen: false, depth: depth, parent: parent, section: section)
        }

        var rows: [SidebarRow] = []
        func walk(_ nodes: [PinnedNode], depth: Int, parent: UUID?) {
            for node in nodes where node.id != hidden {
                switch node {
                case .tab(let id):
                    guard exists(id), let row = row(for: id, depth: depth, parent: parent, section: .pinned) else { continue }
                    rows.append(row)
                case .folder(let folder):
                    rows.append(SidebarRow(id: folder.id, isFolder: true, isOpen: folder.isOpen, depth: depth,
                                           parent: parent, section: .pinned))
                    if folder.isOpen { walk(folder.children, depth: depth + 1, parent: folder.id) }
                }
            }
        }
        walk(tree, depth: 0, parent: nil)
        pinned = rows
        today = ids.filter { $0 != hidden && exists($0) }.compactMap {
            row(for: $0, depth: 0, parent: nil, section: .today)
        }
    }

    func elements(gap: SidebarGap? = nil, highlightEmpty: Bool = false) -> [SidebarElement] {
        var out: [SidebarElement] = [.header]
        if pinned.isEmpty {
            out.append(.emptyPinned(highlighted: highlightEmpty))
        } else {
            out += rows(pinned, gap: gap?.section == .pinned ? gap : nil)
        }
        out += [.divider, .newTab]
        out += rows(today, gap: gap?.section == .today ? gap : nil)
        return out
    }

    private func rows(_ rows: [SidebarRow], gap: SidebarGap?) -> [SidebarElement] {
        var out = rows.map(SidebarElement.row)
        if let gap { out.insert(.gap(depth: gap.depth), at: min(max(gap.index, 0), out.count)) }
        return out
    }

    /// The selected row's slot in `elements`, or `nil` if the selected tab is
    /// hidden (e.g. inside a collapsed folder, lifted by a drag, or a favorite).
    static func selectionSlot(in elements: [SidebarElement], selectedTabID: UUID?, visibleSplitID: UUID?) -> SelectionSlot? {
        var top: CGFloat = 0
        for element in elements {
            if case .row(let row) = element, !row.isFolder {
                let matched = if let splitID = row.splitID {
                    splitID == visibleSplitID
                } else {
                    row.id == selectedTabID
                }
                if matched {
                    return SelectionSlot(top: top, height: element.height - 1)
                }
            }
            top += element.height
        }
        return nil
    }

    /// The row at `y`, with its top, in the list as shown without a drag.
    func row(at y: CGFloat) -> (row: SidebarRow, top: CGFloat)? {
        var top: CGFloat = 0
        for element in elements() {
            if case .row(let row) = element, y >= top, y < top + element.height { return (row, top) }
            top += element.height
        }
        return nil
    }

    /// Where a dragged row whose middle is at `y` would land.
    /// `depthHint`: how deep the pointer's sideways position asks for, used
    /// where more than one depth would make sense (the end of a folder).
    /// `current`: what the list shows now. Positions are read as shown, with
    /// the open slot in place, so what's under the pointer is what you see:
    /// a row steps aside once the dragged row's middle passes its middle,
    /// and the slot holds still while the dragged row is over it.
    func placement(y: CGFloat, depthHint: Int, isFolder: Bool, current: SidebarPlacement? = nil) -> SidebarPlacement {
        let h = Self.rowHeight
        var top: CGFloat = 0
        var pinnedTops: [CGFloat] = []
        var todayTops: [CGFloat] = []
        var dividerMiddle: CGFloat = 0
        for element in elements(gap: current?.gap, highlightEmpty: current == .emptyPinned) {
            switch element {
            case .row(let row): if row.section == .pinned { pinnedTops.append(top) } else { todayTops.append(top) }
            case .divider: dividerMiddle = top + element.height / 2
            default: break
            }
            top += element.height
        }

        // Folders stay pinned; anything else goes to the section it's over.
        guard isFolder || y < dividerMiddle else {
            let index = todayTops.filter { $0 + h / 2 < y }.count
            let target: DropTarget = index == 0 ? .todayStart : .after(today[index - 1].id)
            return .gap(SidebarGap(section: .today, index: index, depth: 0), target)
        }
        guard !pinned.isEmpty else { return .emptyPinned }

        // The middle of a folder's row puts it inside.
        for (i, row) in pinned.enumerated() where row.isFolder {
            if y >= pinnedTops[i] + h * 0.25, y < pinnedTops[i] + h * 0.75 { return .into(row.id) }
        }
        let index = pinnedTops.filter { $0 + h / 2 < y }.count
        let above = index > 0 ? pinned[index - 1] : nil
        let below = index < pinned.count ? pinned[index] : nil
        // Right under an open folder is its first slot; after a folder's last
        // row, any depth from there out to the next row's makes sense.
        let deepest = above.map { $0.isFolder && $0.isOpen ? $0.depth + 1 : $0.depth } ?? 0
        let shallowest = below?.depth ?? 0
        let depth = min(max(depthHint, shallowest), deepest)

        let target: DropTarget
        if let below, depth == below.depth {
            target = .before(below.id)
        } else if let above {
            if above.isFolder, above.isOpen, depth == above.depth + 1 {
                target = .firstIn(above.id)
            } else {
                target = .after(ancestor(of: above, depth: depth).id)
            }
        } else {
            target = .pinnedEnd
        }
        return .gap(SidebarGap(section: .pinned, index: index, depth: depth), target)
    }

    private func ancestor(of row: SidebarRow, depth: Int) -> SidebarRow {
        var current = row
        while current.depth > depth, let parent = current.parent, let next = pinned.first(where: { $0.id == parent }) {
            current = next
        }
        return current
    }
}
