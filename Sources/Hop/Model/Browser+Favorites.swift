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

    /// Whether a tab can become a favorite: one with a page, not one already.
    func canBeFavorite(_ tab: BrowserTab) -> Bool {
        !isPrivate && !isFavorite(tab) && space(tab.spaceID) != nil && (tab.url ?? tab.pinnedURL) != nil
    }

    /// A pinned or Today tab becomes one of its space's favorites: at
    /// `index` among them (where it was dropped), else last.
    func addToFavorites(_ tab: BrowserTab, at index: Int? = nil) {
        guard canBeFavorite(tab), let space = space(tab.spaceID), let url = tab.url ?? tab.pinnedURL else { return }
        withAnimation(.snappy(duration: 0.22)) {
            space.pinned.remove(id: tab.id)
            space.today.removeAll { $0 == tab.id }
            if tab.pinnedURL == nil { tab.pinnedURL = url }
            space.favorites.insert(tab.id, at: min(index ?? space.favorites.count, space.favorites.count))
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
