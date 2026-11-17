import SwiftUI

/// Favorites, as in Arc: the icons above the pinned tabs. They belong to a
/// profile, so every space on it shows the same ones, signed in the same
/// way; a favorite's page stays as it was when you move between those
/// spaces. Closing one unloads it and sends it home, as a pinned tab does.
extension Browser {
    /// The favorites the current space shows.
    var currentFavorites: [BrowserTab] {
        guard !isPrivate else { return [] }
        return (favorites[currentSpace.profileID] ?? []).compactMap { tabs[$0] }
    }

    func isFavorite(_ tab: BrowserTab) -> Bool {
        favorites.values.contains { $0.contains(tab.id) }
    }

    /// A favorite is shown in whichever space of its profile you're in.
    /// False when its profile has no space left to show it from; it then
    /// isn't shown at all, rather than under another profile's sign-ins.
    @discardableResult
    func adoptFavorite(_ tab: BrowserTab) -> Bool {
        guard let profileID = favorites.first(where: { $0.value.contains(tab.id) })?.key else { return true }
        if currentSpace.profileID == profileID {
            tab.spaceID = currentSpaceID
        } else if space(tab.spaceID)?.profileID != profileID {
            guard let home = spaces.first(where: { $0.profileID == profileID }) else { return false }
            tab.spaceID = home.id
        }
        return true
    }

    /// A pinned or Today tab becomes a favorite of its space's profile.
    func addToFavorites(_ tab: BrowserTab) {
        guard !isPrivate, !isFavorite(tab), let space = space(tab.spaceID), let url = tab.url ?? tab.pinnedURL else { return }
        withAnimation(.snappy(duration: 0.22)) {
            leaveSplit(tab)
            space.pinned.remove(id: tab.id)
            space.today.removeAll { $0 == tab.id }
            if tab.pinnedURL == nil { tab.pinnedURL = url }
            favorites[space.profileID, default: []].append(tab.id)
        }
        scheduleSave()
    }

    /// Back among the current space's pinned tabs.
    func moveFavoriteToPinned(_ tab: BrowserTab) {
        guard let profileID = favorites.first(where: { $0.value.contains(tab.id) })?.key else { return }
        withAnimation(.snappy(duration: 0.22)) {
            favorites[profileID]?.removeAll { $0 == tab.id }
            if favorites[profileID]?.isEmpty == true { favorites[profileID] = nil }
            let space = currentSpace.profileID == profileID ? currentSpace
                : spaces.first { $0.profileID == profileID } ?? currentSpace
            tab.spaceID = space.id
            space.pinned.append(.tab(tab.id))
        }
        scheduleSave()
    }

    /// Moves a favorite to another place in its row.
    func moveFavorite(_ tab: BrowserTab, before other: BrowserTab?) {
        guard let profileID = favorites.first(where: { $0.value.contains(tab.id) })?.key,
              var list = favorites[profileID], tab !== other else { return }
        list.removeAll { $0 == tab.id }
        let index = other.flatMap { list.firstIndex(of: $0.id) } ?? list.count
        list.insert(tab.id, at: index)
        withAnimation(.snappy(duration: 0.22)) { favorites[profileID] = list }
        scheduleSave()
    }
}
