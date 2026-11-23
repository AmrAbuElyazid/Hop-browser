import SwiftUI

/// Favorites: the icons above the pinned tabs. Each space has its own, as
/// in Dia, signed in with the space's profile. Closing one unloads it and
/// sends it home, as a pinned tab does.
extension Browser {
    /// The favorites the current space shows.
    var currentFavorites: [BrowserTab] {
        guard !isPrivate else { return [] }
        return currentSpace.favorites.compactMap { tabs[$0] }
    }

    func isFavorite(_ tab: BrowserTab) -> Bool {
        space(tab.spaceID)?.favorites.contains(tab.id) ?? false
    }

    /// A pinned or Today tab becomes one of its space's favorites.
    func addToFavorites(_ tab: BrowserTab) {
        guard !isPrivate, !isFavorite(tab), let space = space(tab.spaceID), let url = tab.url ?? tab.pinnedURL else { return }
        withAnimation(.snappy(duration: 0.22)) {
            leaveSplit(tab)
            space.pinned.remove(id: tab.id)
            space.today.removeAll { $0 == tab.id }
            if tab.pinnedURL == nil { tab.pinnedURL = url }
            space.favorites.append(tab.id)
        }
        scheduleSave()
    }

    /// Back among its space's pinned tabs.
    func moveFavoriteToPinned(_ tab: BrowserTab) {
        guard let space = space(tab.spaceID), space.favorites.contains(tab.id) else { return }
        withAnimation(.snappy(duration: 0.22)) {
            space.favorites.removeAll { $0 == tab.id }
            space.pinned.append(.tab(tab.id))
        }
        scheduleSave()
    }

    /// Moves a favorite to another place in its row.
    func moveFavorite(_ tab: BrowserTab, before other: BrowserTab?) {
        guard let space = space(tab.spaceID), space.favorites.contains(tab.id), tab !== other else { return }
        var list = space.favorites
        list.removeAll { $0 == tab.id }
        let index = other.flatMap { list.firstIndex(of: $0.id) } ?? list.count
        list.insert(tab.id, at: index)
        withAnimation(.snappy(duration: 0.22)) { space.favorites = list }
        scheduleSave()
    }

    /// Puts a space's favorites back in an order they had (a drag called off).
    func restoreFavorites(_ order: [UUID], in space: Space) {
        guard order != space.favorites, Set(order) == Set(space.favorites) else { return }
        withAnimation(.snappy(duration: 0.22)) { space.favorites = order }
        scheduleSave()
    }
}
