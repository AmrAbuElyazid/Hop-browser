import Foundation
import Observation

@Observable
final class Space: Identifiable {
    let id: UUID
    // Shared by every window: a change here is passed on to the other
    // windows' copies of this space (see Library). Only a real change: a
    // list written back as it was (taking a Today tab out of every list,
    // say) mustn't pass on a copy older than another window's change.
    var name: String { didSet { if name != oldValue { shared() } } }
    var tint: SpaceTint { didSet { if tint != oldValue { shared() } } }
    var profileID: UUID { didSet { if profileID != oldValue { shared() } } }
    /// The icons above the pinned tabs: this space's own, as in Dia. They
    /// stay pinned to their page, as pinned tabs do.
    var favorites: [UUID] { didSet { if favorites != oldValue { shared() } } }
    var pinned: [PinnedNode] { didSet { if pinned != oldValue { shared() } } }
    /// The browser space it was brought over from ("arc:<id>", "dia:<profile>/<name>").
    var source: String? { didSet { if source != oldValue { shared() } } }

    // Each window's own.
    /// Unpinned tabs, newest first. They archive themselves after a while.
    var today: [UUID]
    var selectedTabID: UUID?
    /// Splits in this space, this window's own: whenever any member is
    /// selected, the whole split shows side by side.
    var splits: [SplitRecord]
    /// The tabs you've been on, most recent first, and those you opened
    /// from a link behind the page. ⌃Tab walks back through them, and
    /// closing a tab goes back to the one before; a tab you've never opened
    /// (an imported bookmark, say) is never brought up for you.
    var recent: [UUID]

    /// The window's browser this copy is in.
    @ObservationIgnored weak var owner: Browser?

    private func shared() { owner?.sharedPartChanged(self) }

    init(id: UUID = UUID(), name: String, tint: SpaceTint, profileID: UUID, favorites: [UUID] = [],
         pinned: [PinnedNode] = [], today: [UUID] = [], selectedTabID: UUID? = nil, splits: [SplitRecord] = [],
         recent: [UUID] = [], source: String? = nil) {
        self.id = id
        self.name = name
        self.tint = tint
        self.profileID = profileID
        self.favorites = favorites
        self.pinned = pinned
        self.today = today
        self.selectedTabID = selectedTabID
        self.splits = splits
        self.recent = recent
        self.source = source
    }

    convenience init(record: SpaceRecord) {
        self.init(id: record.id, name: record.name, tint: record.tint, profileID: record.profileID,
                  favorites: record.favorites ?? [], pinned: record.pinned, today: record.today,
                  selectedTabID: record.selectedTabID, splits: record.resolvedSplits, recent: record.recent ?? [], source: record.source)
    }

    var record: SpaceRecord {
        SpaceRecord(id: id, name: name, tint: tint, profileID: profileID,
                    pinned: pinned, today: today, selectedTabID: selectedTabID,
                    splits: splits.isEmpty ? nil : splits,
                    favorites: favorites, recent: recent, source: source)
    }

    /// Favorites, then pinned tabs top to bottom, then today's.
    var allTabIDs: [UUID] { favorites + pinned.tabIDs + today }

    /// The tabs every window has: favorites and pinned tabs.
    var sharedTabIDs: Set<UUID> { Set(favorites + pinned.tabIDs) }

    /// You've been on this tab now.
    func visited(_ id: UUID) {
        recent.removeAll { $0 == id }
        recent.insert(id, at: 0)
        if recent.count > 60 { recent.removeLast(recent.count - 60) }
    }

    /// A tab opened from a link behind the page: next in line after the one
    /// you're on, so one ⌃Tab (or closing this one) goes there.
    func openedBehind(_ id: UUID) {
        recent.removeAll { $0 == id }
        let current = selectedTabID.map { recent.first == $0 } ?? false
        recent.insert(id, at: current ? 1 : 0)
        if recent.count > 60 { recent.removeLast(recent.count - 60) }
    }

    /// Removes `id` from any split it belongs to, collapsing splits below 2 panes.
    func removeFromSplits(_ id: UUID) {
        var changed = false
        var updated: [SplitRecord] = []
        for var split in splits {
            guard let index = split.tabIDs.firstIndex(of: id) else {
                updated.append(split)
                continue
            }
            changed = true
            split.tabIDs.remove(at: index)
            if split.widths.indices.contains(index) { split.widths.remove(at: index) }
            if split.tabIDs.count >= 2 {
                split.widths = SplitRecord.normalizedWidths(split.widths, count: split.tabIDs.count)
                updated.append(split)
            }
        }
        if changed { splits = updated }
    }

    /// Takes a tab out of every list (it's gone, or moving to another space).
    func forget(_ id: UUID) {
        removeFromSplits(id)
        favorites.removeAll { $0 == id }
        pinned.remove(id: id)
        today.removeAll { $0 == id }
        recent.removeAll { $0 == id }
        if selectedTabID == id { selectedTabID = nil }
    }
}
