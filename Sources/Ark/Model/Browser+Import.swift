import Foundation

struct ImportResult: Equatable {
    var spaces = 0
    var tabs = 0
    var favorites = 0
    var history = 0
    var archived = 0
    var passwords = 0
    /// Passwords that couldn't be read (macOS didn't hand over the key, say).
    var passwordsMissed = 0
}

/// What was read from another browser, ready to bring in.
struct ImportBundle {
    var source: ImportSource
    var sidebar: ArcSidebar?
    var history: [String: [HistoryEntry]] = [:]
    var archive: [Import.ArchivedItem] = []
    var logins: [ImportedLogin] = []
    var loginsMissed = 0

    /// Reads everything asked for. History and archive files can be large,
    /// so this runs off the main thread.
    nonisolated static func read(_ source: ImportSource, sidebar: Bool, history: Bool, archive: Bool,
                                 passwords: Bool = false) async -> ImportBundle {
        let sidebarData = sidebar ? await MainActor.run { source.sidebar() } : nil
        let profiles = await MainActor.run { source.profiles }
        let pages = history ? Dictionary(uniqueKeysWithValues: profiles.map { ($0, Import.history(from: source, profile: $0)) }) : [:]
        let archived = archive ? await MainActor.run { Import.archive(from: source) } : []
        // Asks macOS for the browser's key: you'll be asked to allow it.
        let found: (logins: [ImportedLogin], undecrypted: Int) = passwords ? ImportPasswords.read(source) : ([], 0)
        return ImportBundle(source: source, sidebar: sidebarData, history: pages, archive: archived,
                            logins: found.logins, loginsMissed: found.undecrypted)
    }
}

extension Browser {
    /// Brings in another browser's setup. Its spaces come in as new spaces,
    /// pinned tabs and folders as they were, favorites into the favorites
    /// row, history into the matching profile, archived tabs into the
    /// archive. The browser's main profile goes into the profile you use
    /// now; another into an Ark profile of the same name, made if needed.
    /// An untouched, empty starting space is tidied away.
    func migrate(_ bundle: ImportBundle) -> ImportResult {
        var result = ImportResult()
        let source = bundle.source
        let names = source.profileNames()
        let primary = Self.primaryProfile(of: source, among: Array(Set((bundle.sidebar?.spaces.map(\.profile) ?? []) + bundle.history.keys)))
        func profileID(_ folder: String) -> UUID {
            if folder == primary { return currentSpace.profileID }
            let name = names[folder] ?? folder
            if let existing = profiles.first(where: { $0.name == name }) { return existing.id }
            return createProfile(named: name).id
        }
        let emptyStart = spaces.count == 1 && currentSpace.allTabIDs.isEmpty && (favorites[currentSpace.profileID] ?? []).isEmpty
            ? currentSpace : nil

        var used = Set(spaces.map(\.tint))
        /// A space of the profile a source profile maps to, made (named after
        /// it) if that profile has none, so its favorites and archive have a home.
        func home(for folder: String) -> Space {
            let profile = profileID(folder)
            if let space = spaces.first(where: { $0.profileID == profile && $0 !== emptyStart })
                ?? spaces.first(where: { $0.profileID == profile }) { return space }
            let space = Space(name: uniqueSpaceName(names[folder] ?? folder, ignoring: emptyStart), tint: nextTint(&used), profileID: profile)
            spaces.append(space)
            result.spaces += 1
            return space
        }
        var spaceFor: [String: Space] = [:]
        /// The first imported space of each source profile, for archived tabs known only by profile (Dia's).
        var spaceForProfile: [String: Space] = [:]
        if let sidebar = bundle.sidebar {
            for imported in sidebar.spaces {
                let space = Space(name: uniqueSpaceName(imported.name, ignoring: emptyStart), tint: nextTint(&used),
                                  profileID: profileID(imported.profile))
                space.pinned = adopt(imported.pinned, into: space, count: &result.tabs)
                spaces.append(space)
                if let id = imported.sourceID { spaceFor[id] = space }
                if spaceForProfile[imported.profile] == nil { spaceForProfile[imported.profile] = space }
                result.spaces += 1
            }
            for (folder, items) in sidebar.favoritesByProfile where !items.isEmpty {
                let profile = profileID(folder)
                let home = home(for: folder)
                let known = Set((favorites[profile] ?? []).compactMap { tabs[$0]?.pinnedURL })
                for item in items where !known.contains(item.url) {
                    let tab = BrowserTab(spaceID: home.id, url: item.url, title: item.title, pinnedURL: item.url)
                    tabs[tab.id] = tab
                    favorites[profile, default: []].append(tab.id)
                    result.favorites += 1
                }
            }
        }
        for (folder, entries) in bundle.history {
            result.history += history(for: profileID(folder)).merge(entries)
        }
        if !bundle.archive.isEmpty {
            let known = Set(archive.map(\.url))
            let fallback = spaceFor.values.first ?? currentSpace
            let added = bundle.archive.filter { !known.contains($0.url) }.map { item in
                ArchivedTab(url: item.url, title: item.title, archivedAt: item.archivedAt,
                            spaceID: (item.space.flatMap { spaceFor[$0] } ?? item.profile.flatMap { spaceForProfile[$0] }
                                      ?? item.profile.map(home(for:)) ?? fallback).id)
            }
            archive = Array((archive + added).sorted { $0.archivedAt > $1.archivedAt }.prefix(500))
            result.archived = added.count
        }
        // Passwords into Ark's Keychain items; one already saved in Ark is kept.
        for login in bundle.logins {
            let credential = Credential(host: login.host, username: login.username)
            guard Passwords.password(for: credential) == nil else { continue }
            if Passwords.save(login.password, for: credential) { result.passwords += 1 } else { result.passwordsMissed += 1 }
        }
        result.passwordsMissed += bundle.loginsMissed
        prefetchIcons()
        if let emptyStart, result.spaces > 0, emptyStart.allTabIDs.isEmpty,
           let first = spaces.first(where: { $0.id != emptyStart.id }) {
            switchToSpace(first)
            delete(emptyStart)
        }
        scheduleSave()
        return result
    }

    /// The source's profile that maps to the one you use now: its only
    /// profile, or Chromium's "Default".
    private static func primaryProfile(of source: ImportSource, among used: [String]) -> String {
        let all = Set(source.profiles + used)
        if all.count == 1, let only = all.first { return only }
        return all.contains("Default") ? "Default" : (all.sorted().first ?? "Default")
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

    /// `ignoring`: the empty starting space about to be tidied away, whose name is free.
    private func uniqueSpaceName(_ name: String, ignoring: Space? = nil) -> String {
        let taken = Set(spaces.filter { $0 !== ignoring }.map(\.name))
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
