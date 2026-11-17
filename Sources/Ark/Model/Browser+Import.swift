import Foundation

struct ImportResult: Equatable {
    var spaces = 0
    var tabs = 0
    var history = 0
}

extension Browser {
    /// Arc's spaces become Ark spaces, pinned tabs and folders as they were,
    /// its favorites a folder at the top of each space of their profile.
    /// Arc's main profile goes into the profile you use now; another Arc
    /// profile into an Ark profile of the same name, made if needed.
    func importFromArc(sidebar arc: ArcSidebar?, history: [String: [HistoryEntry]]) -> ImportResult {
        var result = ImportResult()
        let names = ImportSource.arc.profileNames()
        if let arc {
            var used = Set(spaces.map(\.tint))
            for arcSpace in arc.spaces {
                let space = Space(name: uniqueSpaceName(arcSpace.name), tint: nextTint(&used),
                                  profileID: profileID(forImported: arcSpace.profile, names: names))
                var pinned = adopt(arcSpace.pinned, into: space, count: &result.tabs)
                if let favorites = arc.favoritesByProfile[arcSpace.profile], !favorites.isEmpty {
                    let tabs = adopt(favorites.map { .item($0) }, into: space, count: &result.tabs)
                    pinned.insert(.folder(Folder(name: "Favorites", children: tabs)), at: 0)
                }
                space.pinned = pinned
                spaces.append(space)
                result.spaces += 1
            }
        }
        for (profile, entries) in history {
            result.history += self.history(for: profileID(forImported: profile, names: names)).merge(entries)
        }
        scheduleSave()
        return result
    }

    /// Dia's bookmarks bar becomes a folder in the current space; its history
    /// goes to the matching profile, as Arc's does.
    func importFromDia(bookmarks: [ArcSidebar.Node], history: [String: [HistoryEntry]]) -> ImportResult {
        var result = ImportResult()
        let names = ImportSource.dia.profileNames()
        if !bookmarks.isEmpty {
            let space = currentSpace
            let children = adopt(bookmarks, into: space, count: &result.tabs)
            space.pinned.append(.folder(Folder(name: "Dia Bookmarks", isOpen: false, children: children)))
        }
        for (profile, entries) in history {
            result.history += self.history(for: profileID(forImported: profile, names: names)).merge(entries)
        }
        scheduleSave()
        return result
    }

    /// Imported pages as pinned tabs, asleep until opened.
    private func adopt(_ nodes: [ArcSidebar.Node], into space: Space, count: inout Int) -> [PinnedNode] {
        nodes.map { node in
            switch node {
            case .item(let item):
                let tab = BrowserTab(spaceID: space.id, url: item.url, title: item.title, pinnedURL: item.url)
                tabs[tab.id] = tab
                count += 1
                return .tab(tab.id)
            case .folder(let folder):
                return .folder(Folder(name: folder.title, isOpen: false, children: adopt(folder.items, into: space, count: &count)))
            }
        }
    }

    private func profileID(forImported folder: String, names: [String: String]) -> UUID {
        if folder == "Default" { return currentSpace.profileID }
        let name = names[folder] ?? folder
        if let existing = profiles.first(where: { $0.name == name }) { return existing.id }
        return createProfile(named: name).id
    }

    private func uniqueSpaceName(_ name: String) -> String {
        let taken = Set(spaces.map(\.name))
        guard taken.contains(name) else { return name }
        var n = 2
        while taken.contains("\(name) \(n)") { n += 1 }
        return "\(name) \(n)"
    }

    private func nextTint(_ used: inout Set<SpaceTint>) -> SpaceTint {
        let tint = SpaceTint.allCases.first { !used.contains($0) } ?? SpaceTint.allCases[used.count % SpaceTint.allCases.count]
        used.insert(tint)
        return tint
    }
}
