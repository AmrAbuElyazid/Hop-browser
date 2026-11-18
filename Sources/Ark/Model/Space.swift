import Foundation
import Observation

@Observable
final class Space: Identifiable {
    let id: UUID
    var name: String
    var tint: SpaceTint
    var profileID: UUID
    /// The icons above the pinned tabs: this space's own, as in Dia. They
    /// stay pinned to their page, as pinned tabs do.
    var favorites: [UUID]
    var pinned: [PinnedNode]
    /// Unpinned tabs, newest first. They archive themselves after a while.
    var today: [UUID]
    var selectedTabID: UUID?
    /// Two of its tabs shown side by side, whenever either is selected.
    var split: SplitRecord?
    /// The tabs you've been on, most recent first. ⌃Tab walks back through
    /// them, and closing a tab goes back to the one before; a tab you've
    /// never opened is never brought up for you.
    var recent: [UUID]
    /// The browser space it was brought over from ("arc:<id>", "dia:<profile>/<name>").
    var source: String?

    init(id: UUID = UUID(), name: String, tint: SpaceTint, profileID: UUID, favorites: [UUID] = [],
         pinned: [PinnedNode] = [], today: [UUID] = [], selectedTabID: UUID? = nil, split: SplitRecord? = nil,
         recent: [UUID] = [], source: String? = nil) {
        self.id = id
        self.name = name
        self.tint = tint
        self.profileID = profileID
        self.favorites = favorites
        self.pinned = pinned
        self.today = today
        self.selectedTabID = selectedTabID
        self.split = split
        self.recent = recent
        self.source = source
    }

    convenience init(record: SpaceRecord) {
        self.init(id: record.id, name: record.name, tint: record.tint, profileID: record.profileID,
                  favorites: record.favorites ?? [], pinned: record.pinned, today: record.today,
                  selectedTabID: record.selectedTabID, split: record.split, recent: record.recent ?? [], source: record.source)
    }

    var record: SpaceRecord {
        SpaceRecord(id: id, name: name, tint: tint, profileID: profileID,
                    pinned: pinned, today: today, selectedTabID: selectedTabID, split: split,
                    favorites: favorites, recent: recent, source: source)
    }

    /// Favorites, then pinned tabs top to bottom, then today's.
    var allTabIDs: [UUID] { favorites + pinned.tabIDs + today }

    /// You've been on this tab now.
    func visited(_ id: UUID) {
        recent.removeAll { $0 == id }
        recent.insert(id, at: 0)
        if recent.count > 60 { recent.removeLast(recent.count - 60) }
    }

    /// Takes a tab out of every list (it's gone, or moving to another space).
    func forget(_ id: UUID) {
        favorites.removeAll { $0 == id }
        pinned.remove(id: id)
        today.removeAll { $0 == id }
        recent.removeAll { $0 == id }
        if selectedTabID == id { selectedTabID = nil }
    }
}
