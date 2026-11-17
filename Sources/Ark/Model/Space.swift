import Foundation
import Observation

@Observable
final class Space: Identifiable {
    let id: UUID
    var name: String
    var tint: SpaceTint
    var profileID: UUID
    var pinned: [PinnedNode]
    /// Unpinned tabs, newest first. They archive themselves after a while.
    var today: [UUID]
    var selectedTabID: UUID?
    /// Two of its tabs shown side by side, whenever either is selected.
    var split: SplitRecord?

    init(id: UUID = UUID(), name: String, tint: SpaceTint, profileID: UUID,
         pinned: [PinnedNode] = [], today: [UUID] = [], selectedTabID: UUID? = nil, split: SplitRecord? = nil) {
        self.id = id
        self.name = name
        self.tint = tint
        self.profileID = profileID
        self.pinned = pinned
        self.today = today
        self.selectedTabID = selectedTabID
        self.split = split
    }

    convenience init(record: SpaceRecord) {
        self.init(id: record.id, name: record.name, tint: record.tint, profileID: record.profileID,
                  pinned: record.pinned, today: record.today, selectedTabID: record.selectedTabID, split: record.split)
    }

    var record: SpaceRecord {
        SpaceRecord(id: id, name: name, tint: tint, profileID: profileID,
                    pinned: pinned, today: today, selectedTabID: selectedTabID, split: split)
    }

    /// Pinned tabs top to bottom, then today's.
    var allTabIDs: [UUID] { pinned.tabIDs + today }
}
