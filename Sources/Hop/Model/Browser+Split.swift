import SwiftUI

/// Split view: two tabs of a space side by side. The pair stays together in
/// the space; selecting either shows both, selecting another tab shows that
/// one alone until you come back to the pair.
extension Browser {
    /// The split on screen now: the current space's, if its selected tab is in it.
    var visibleSplit: (first: BrowserTab, second: BrowserTab, fraction: Double)? {
        let space = currentSpace
        guard let split = space.split, let selected = space.selectedTabID, split.tabIDs.contains(selected),
              split.tabIDs.count == 2, let first = tabs[split.tabIDs[0]], let second = tabs[split.tabIDs[1]] else { return nil }
        return (first, second, split.fraction)
    }

    /// The tabs a space shows when you're in it: its selected tab, and the
    /// other half of a split it's in. Neither sleeps nor archives.
    func shownTabs(in space: Space) -> Set<UUID> {
        guard let selected = space.selectedTabID else { return [] }
        if let split = space.split, split.tabIDs.contains(selected) { return Set(split.tabIDs) }
        return [selected]
    }

    func split(of tab: BrowserTab) -> SplitRecord? {
        guard let split = space(tab.spaceID)?.split, split.tabIDs.contains(tab.id) else { return nil }
        return split
    }

    /// Shows `tab` beside the selected one. Any split the space had ends.
    func splitWithCurrent(_ tab: BrowserTab) {
        guard let current = selectedTab, current !== tab, current.spaceID == tab.spaceID,
              let space = space(tab.spaceID) else { return }
        withAnimation(.snappy(duration: 0.25)) {
            space.split = SplitRecord(tabIDs: [current.id, tab.id])
        }
        // On screen now, so it's a tab you've been on.
        space.openedBehind(tab.id)
        wake(tab)
        wake(current)
        scheduleSave()
    }

    func closeSplit() {
        guard currentSpace.split != nil else { return }
        withAnimation(.snappy(duration: 0.25)) { currentSpace.split = nil }
        scheduleSave()
    }

    func setSplitFraction(_ fraction: Double) {
        currentSpace.split?.fraction = min(0.8, max(0.2, fraction))
        scheduleSave()
    }

    /// A tab going away takes its split with it. Returns the other half,
    /// which is what to show if this one was in front.
    @discardableResult
    func leaveSplit(_ tab: BrowserTab) -> BrowserTab? {
        guard let space = space(tab.spaceID), let split = space.split, split.tabIDs.contains(tab.id) else { return nil }
        space.split = nil
        return split.tabIDs.first { $0 != tab.id }.flatMap { tabs[$0] }
    }
}
