import Foundation

/// A folder with how deep it sits, for menus that list every folder.
struct FolderEntry: Identifiable {
    let folder: Folder
    let depth: Int
    var id: UUID { folder.id }
}

// Operations on a space's pinned tree. Values in, values out: the caller
// assigns the result back, so a change is one assignment to observe.
extension Array where Element == PinnedNode {
    func node(_ id: UUID) -> PinnedNode? {
        for node in self {
            if node.id == id { return node }
            if case .folder(let folder) = node, let found = folder.children.node(id) { return found }
        }
        return nil
    }

    func contains(id: UUID) -> Bool { node(id) != nil }

    /// Every tab in the tree, top to bottom.
    var tabIDs: [UUID] {
        flatMap { node -> [UUID] in
            switch node {
            case .tab(let id): [id]
            case .folder(let folder): folder.children.tabIDs
            }
        }
    }

    /// Tabs currently visible in the sidebar (omitting tabs inside closed folders).
    var visibleTabIDs: [UUID] {
        flatMap { node -> [UUID] in
            switch node {
            case .tab(let id): [id]
            case .folder(let folder): folder.isOpen ? folder.children.visibleTabIDs : []
            }
        }
    }

    var folders: [FolderEntry] { folders(depth: 0) }

    private func folders(depth: Int) -> [FolderEntry] {
        flatMap { node -> [FolderEntry] in
            guard case .folder(let folder) = node else { return [] }
            return [FolderEntry(folder: folder, depth: depth)] + folder.children.folders(depth: depth + 1)
        }
    }

    /// Where `id` sits: its folder (nil for the top level) and its index there.
    func location(of id: UUID, parent: UUID? = nil) -> (parent: UUID?, index: Int)? {
        for (index, node) in enumerated() {
            if node.id == id { return (parent, index) }
            if case .folder(let folder) = node, let found = folder.children.location(of: id, parent: folder.id) {
                return found
            }
        }
        return nil
    }

    @discardableResult
    mutating func remove(id: UUID) -> PinnedNode? {
        if let index = firstIndex(where: { $0.id == id }) { return remove(at: index) }
        for index in indices {
            if case .folder(var folder) = self[index], let removed = folder.children.remove(id: id) {
                self[index] = .folder(folder)
                return removed
            }
        }
        return nil
    }

    /// Inserts into the folder `parent` (nil: the top level), opening it
    /// unless told not to.
    @discardableResult
    mutating func insert(_ node: PinnedNode, parent: UUID?, at index: Int, opening: Bool = true) -> Bool {
        guard let parent else {
            insert(node, at: Swift.min(Swift.max(index, 0), count))
            return true
        }
        for i in indices {
            guard case .folder(var folder) = self[i] else { continue }
            if folder.id == parent {
                folder.children.insert(node, at: Swift.min(Swift.max(index, 0), folder.children.count))
                if opening { folder.isOpen = true }
                self[i] = .folder(folder)
                return true
            }
            if folder.children.insert(node, parent: parent, at: index, opening: opening) {
                self[i] = .folder(folder)
                return true
            }
        }
        return false
    }

    mutating func updateFolder(_ id: UUID, _ change: (inout Folder) -> Void) {
        for i in indices {
            guard case .folder(var folder) = self[i] else { continue }
            if folder.id == id {
                change(&folder)
                self[i] = .folder(folder)
                return
            }
            if folder.children.contains(id: id) {
                folder.children.updateFolder(id, change)
                self[i] = .folder(folder)
                return
            }
        }
    }

    /// The tree without the tabs `keep` rejects.
    func pruned(keeping keep: (UUID) -> Bool) -> [PinnedNode] {
        compactMap { node in
            switch node {
            case .tab(let id):
                return keep(id) ? node : nil
            case .folder(var folder):
                folder.children = folder.children.pruned(keeping: keep)
                return .folder(folder)
            }
        }
    }
}
