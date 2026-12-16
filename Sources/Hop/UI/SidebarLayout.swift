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
    var folderID: UUID? = nil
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

    nonisolated enum ID: Hashable, Sendable {
        case header, empty, row(UUID), split(UUID), gap, divider, newTab
    }

    var id: ID {
        switch self {
        case .header: .header
        case .emptyPinned: .empty
        case .row(let row): row.splitID.map(ID.split) ?? .row(row.id)
        case .gap: .gap
        case .divider: .divider
        case .newTab: .newTab
        }
    }

    var height: CGFloat {
        switch self {
        case .header: 38
        case .emptyPinned: 34
        case .row, .gap, .newTab: SidebarLayout.rowHeight
        case .divider: 44
        }
    }
}

/// A space's pinned tree and Today list, flattened to rows the way the
/// sidebar shows them, and the rules for dropping a dragged row among them.
struct SidebarLayout {
    /// A row and the 1pt below it.
    static let rowHeight: CGFloat = 33
    static let indent: CGFloat = 14
    static let coordinateSpace = "sidebar-list"

    let pinned: [SidebarRow]
    let today: [SidebarRow]
    let folders: [UUID: Folder]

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
        // Index visible positions once. Scanning the entire tree for each
        // split used to dominate drag time in a space with many pairs.
        var splitMembers = Set<UUID>()
        var hosts: [UUID: (split: SplitRecord, tabs: [UUID])] = [:]
        if !splits.isEmpty {
            let order = tree.visibleTabIDs + ids
            let rank = Dictionary(order.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
            for split in splits {
                let members = split.tabIDs.filter(exists)
                guard members.count >= 2,
                      let host = members.min(by: { rank[$0, default: .max] < rank[$1, default: .max] }),
                      rank[host] != nil else { continue }
                hosts[host] = (split, members)
                splitMembers.formUnion(members)
            }
        }
        /// A tab's row: a split's where it hosts one, none where it's in one
        /// it doesn't host, else its own.
        func row(for id: UUID, depth: Int, parent: UUID?, section: SidebarRow.Section) -> SidebarRow? {
            if let hosted = hosts[id] {
                return SidebarRow(id: id, isFolder: false, isOpen: false, depth: depth, parent: parent, section: section,
                                  splitID: hosted.split.id, splitTabIDs: hosted.tabs)
            }
            guard !splitMembers.contains(id) else { return nil }
            return SidebarRow(id: id, isFolder: false, isOpen: false, depth: depth, parent: parent, section: section)
        }

        var rows: [SidebarRow] = []
        var folderIndex: [UUID: Folder] = [:]
        func walk(_ nodes: [PinnedNode], depth: Int, parent: UUID?) {
            for node in nodes where node.id != hidden {
                switch node {
                case .tab(let id):
                    guard exists(id), let row = row(for: id, depth: depth, parent: parent, section: .pinned) else { continue }
                    rows.append(row)
                case .folder(let folder):
                    folderIndex[folder.id] = folder
                    rows.append(SidebarRow(id: folder.id, isFolder: true, isOpen: folder.isOpen, depth: depth,
                                           parent: parent, section: .pinned))
                    if folder.isOpen { walk(folder.children, depth: depth + 1, parent: folder.id) }
                }
            }
        }
        walk(tree, depth: 0, parent: nil)
        folders = folderIndex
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

    /// Prefer the visible tab or split. Only search collapsed subtrees when
    /// the selected page has no row of its own.
    func selectionSlot(in elements: [SidebarElement], selectedTabID: UUID?, visibleSplitID: UUID?) -> SelectionSlot? {
        guard let selectedTabID else { return nil }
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
        // The folder index stops at each closed folder, so only the visible
        // ancestor can match, even when several levels are collapsed.
        guard let folder = folders.values.first(where: { !$0.isOpen && $0.children.contains(id: selectedTabID) }) else {
            return nil
        }
        let above = elements.prefix { $0.id != .row(folder.id) }
        return SelectionSlot(top: above.reduce(0) { $0 + $1.height }, height: Self.rowHeight - 1, folderID: folder.id)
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
        let gap = current?.gap
        let start = SidebarElement.header.height
        let pinnedHeight = pinned.isEmpty ? SidebarElement.emptyPinned(highlighted: false).height
            : CGFloat(pinned.count + (gap?.section == .pinned ? 1 : 0)) * h
        let divider = start + pinnedHeight

        // Collapse the open slot back to a single boundary. All other
        // rows are uniform, so no per-pointer arrays or traversal are needed.
        func position(from top: CGFloat, in section: SidebarRow.Section, count: Int) -> CGFloat {
            let offset = y - top
            guard let gap, gap.section == section else { return offset }
            let slot = CGFloat(min(max(0, gap.index), count)) * h
            return offset - min(h, max(0, offset - slot))
        }
        func insertion(_ offset: CGFloat, count: Int) -> Int {
            // At exactly the middle, the row hasn't stepped aside yet.
            Int(min(CGFloat(count), max(0, ceil((offset - h / 2) / h))))
        }

        if !isFolder, y >= divider + SidebarElement.divider.height / 2 {
            let top = divider + SidebarElement.divider.height + SidebarElement.newTab.height
            let index = insertion(position(from: top, in: .today, count: today.count), count: today.count)
            let target: DropTarget = index == 0 ? .todayStart : .after(today[index - 1].id)
            return .gap(SidebarGap(section: .today, index: index, depth: 0), target)
        }
        guard !pinned.isEmpty else { return .emptyPinned }

        let offset = position(from: start, in: .pinned, count: pinned.count)
        if offset >= 0, offset < CGFloat(pinned.count) * h {
            let row = pinned[Int(offset / h)]
            let within = offset.truncatingRemainder(dividingBy: h)
            if row.isFolder, within >= h * 0.25, within < h * 0.75 { return .into(row.id) }
        }
        let index = insertion(offset, count: pinned.count)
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
