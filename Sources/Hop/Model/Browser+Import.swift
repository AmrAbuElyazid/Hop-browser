import Foundation
import WebKit

struct ImportResult: Equatable {
    var spaces = 0
    var tabs = 0
    var favorites = 0
    var history = 0
    var archived = 0
    var passwords = 0
    /// Passwords that couldn't be read (macOS didn't hand over the key, say).
    var passwordsMissed = 0
    /// Cookies, which keep you signed in to sites (counted by cookieImport,
    /// as they go in), and ones that couldn't be read.
    var cookies = 0
    var cookiesMissed = 0
    /// Dia's pinned tabs couldn't be asked for, and why.
    var pinnedMissed: DiaScripting.Outcome? = nil
}

/// What was read from another browser, ready to bring in.
struct ImportBundle {
    var source: ImportSource
    var sidebar: ArcSidebar?
    var history: [String: [HistoryEntry]] = [:]
    var archive: [Import.ArchivedItem] = []
    var logins: [ImportedLogin] = []
    var loginsMissed = 0
    /// Cookies by the source's profile folder.
    var cookies: [String: [ImportedCookie]] = [:]
    var cookiesMissed = 0
    /// macOS didn't hand over the key: the encrypted ones, sign-ins above all, are still to come.
    var cookiesLocked = false
    /// What Dia said when asked for its pinned tabs.
    var diaPinned: DiaScripting.Outcome? = nil
    /// The browser's own icons for the sidebar's sites, by host.
    var icons: [String: Data] = [:]

    /// Reads everything asked for. History and archive files can be large,
    /// so this runs off the main thread.
    nonisolated static func read(_ source: ImportSource, sidebar: Bool, history: Bool, archive: Bool,
                                 passwords: Bool = false, cookies: Bool = false) async -> ImportBundle {
        // Dia's pinned tabs aren't in its files: Dia is asked for them.
        // Cancelled (the sheet's Cancel), it stops at the next step, and
        // above all before asking macOS for the key.
        let diaPinned = sidebar && source == .dia ? await DiaScripting.pinnedTabs() : nil
        if Task.isCancelled { return ImportBundle(source: source) }
        let pinned: [String: [ArcSidebar.Item]] = if case .found(let found)? = diaPinned { found } else { [:] }
        let sidebarData = sidebar ? await MainActor.run { source.sidebar(pinned: pinned) } : nil
        let icons = sidebarData.map { ImportIcons.read(source, hosts: ImportIcons.hosts(in: $0)) } ?? [:]
        let profiles = await MainActor.run { source.profiles }
        let pages = history ? Dictionary(uniqueKeysWithValues: profiles.map { ($0, Import.history(from: source, profile: $0)) }) : [:]
        let archived = archive ? await MainActor.run { Import.archive(from: source) } : []
        if Task.isCancelled { return ImportBundle(source: source) }
        // Asks macOS for the browser's key, once: you'll be asked to allow it.
        let key = passwords || cookies ? ImportPasswords.key(for: source) : nil
        let found: (logins: [ImportedLogin], undecrypted: Int) = passwords ? ImportPasswords.read(source, key: key) : ([], 0)
        let jar: (byProfile: [String: [ImportedCookie]], undecrypted: Int) = cookies ? ImportCookies.read(source, key: key) : ([:], 0)
        return ImportBundle(source: source, sidebar: sidebarData, history: pages, archive: archived,
                            logins: found.logins, loginsMissed: found.undecrypted,
                            cookies: jar.byProfile, cookiesMissed: jar.undecrypted,
                            cookiesLocked: key == nil && jar.undecrypted > 0, diaPinned: diaPinned, icons: icons)
    }
}

extension Browser {
    /// Brings in another browser's setup. Its spaces come in as new spaces
    /// (or into the space of the same name and profile, if they came over
    /// before), pinned tabs and folders as they were, icons into each
    /// space's favorites, history into the matching profile, archived tabs
    /// into the archive. The browser's main profile goes into the profile
    /// you use now (or `destination`, chosen in the sheet), and again on
    /// later move-overs; another into a Hop profile of the same name, made
    /// if needed. An untouched, empty starting space is tidied away. Nothing
    /// is added twice, so moving over again only brings what's new.
    func migrate(_ bundle: ImportBundle, into destination: UUID? = nil) -> ImportResult {
        // Every window's latest first: a pin another window just made is in
        // this window's copies before anything merges into them.
        library.passOnNow()
        var result = ImportResult()
        let source = bundle.source
        let names = source.profileNames()
        let primary = Self.primaryProfile(of: source, among: Array(Set((bundle.sidebar?.spaces.map(\.profile) ?? []) + bundle.history.keys + bundle.cookies.keys)))
        /// The Hop profile a source profile goes into: the one it went into
        /// before, if it still exists, so moving over again from another
        /// space doesn't pour its sign-ins into that space's profile.
        func profileID(_ folder: String) -> UUID {
            let key = Self.importKey(source, folder)
            if folder == primary, let destination, profiles.contains(where: { $0.id == destination }) {
                importedProfiles[key] = destination
                return destination
            }
            if let known = importedProfiles[key], profiles.contains(where: { $0.id == known }) { return known }
            let name = names[folder] ?? folder
            let chosen = folder == primary ? currentSpace.profileID
                : profiles.first(where: { $0.name == name })?.id ?? createProfile(named: name).id
            importedProfiles[key] = chosen
            return chosen
        }
        // Untouched in every window: another window's Today, or a pin it made
        // that hasn't reached this one yet, keeps it.
        let start = currentSpace
        let untouched = library.browsers.allSatisfy { $0.space(start.id)?.allTabIDs.isEmpty ?? true }
        let emptyStart = spaces.count == 1 && untouched ? start : nil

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
                let profile = profileID(imported.profile)
                let origin = imported.identity(in: source)
                let space: Space
                // Brought over before (known by where it came from, or, for one
                // brought over before Hop noted that, by name and profile):
                // what's new is added to it, nothing twice.
                // Into the profile it's going to now: a space it left in another
                // profile stays there, signed in as it was, and a new one is made.
                let before = spaces.first(where: { $0.source == origin && $0.profileID == profile })
                    ?? spaces.first(where: { $0.source == nil && $0.name == imported.name && $0.profileID == profile && $0 !== emptyStart })
                // Pages the space had before this, in any list and wherever you've moved them since.
                var known = Set((before?.allTabIDs ?? []).compactMap { tabs[$0].flatMap { ($0.pinnedURL ?? $0.url).map(Import.pageKey) } })
                let had = known
                if let before {
                    space = before
                    space.pinned = merge(imported.pinned, into: space.pinned, of: space, known: &known, count: &result.tabs)
                } else {
                    space = Space(name: uniqueSpaceName(imported.name, ignoring: emptyStart), tint: nextTint(&used), profileID: profile)
                    space.pinned = adopt(imported.pinned, into: space, count: &result.tabs)
                    spaces.append(space)
                    result.spaces += 1
                }
                space.source = origin
                let icons = sidebar.favorites(of: imported)
                space.favorites += adoptFavorites(icons, into: space, known: had, count: &result.favorites)
                // Brought over before with fewer of them: in the browser's order again,
                // unless some were added here since.
                let order = Dictionary(icons.enumerated().map { (Import.pageKey($1.url), $0) }, uniquingKeysWith: { first, _ in first })
                let places = space.favorites.map { tabs[$0]?.pinnedURL.flatMap { order[Import.pageKey($0)] } }
                if !icons.isEmpty, places.allSatisfy({ $0 != nil }) {
                    space.favorites = zip(space.favorites, places).sorted { $0.1! < $1.1! }.map(\.0)
                }
                if let id = imported.sourceID { spaceFor[id] = space }
                if spaceForProfile[imported.profile] == nil { spaceForProfile[imported.profile] = space }
            }
            // A profile's favorites with none of its spaces coming in go to a space of its own.
            for (folder, items) in sidebar.homelessFavorites {
                let home = home(for: folder)
                let had = Set(home.allTabIDs.compactMap { tabs[$0].flatMap { ($0.pinnedURL ?? $0.url).map(Import.pageKey) } })
                home.favorites += adoptFavorites(items, into: home, known: had, count: &result.favorites)
            }
        }
        // Together, where two of its profiles go into the same one here.
        var pages: [UUID: [HistoryEntry]] = [:]
        for (folder, entries) in bundle.history { pages[profileID(folder), default: []] += entries }
        for (profile, entries) in pages { result.history += history(for: profile).merge(entries) }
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
        // Passwords into Hop's Keychain items; one already saved in Hop is kept.
        for login in bundle.logins {
            let credential = Credential(host: login.host, username: login.username)
            guard Passwords.password(for: credential) == nil else { continue }
            if Passwords.save(login.password, for: credential) { result.passwords += 1 } else { result.passwordsMissed += 1 }
        }
        result.passwordsMissed += bundle.loginsMissed
        if let asked = bundle.diaPinned, asked == .notAllowed || asked == .unavailable { result.pinnedMissed = asked }
        // Cookies into each matching profile's website data; the sheet waits for cookieImport.
        var jars: [(source: String, profile: UUID, store: WKWebsiteDataStore, cookies: [HTTPCookie])] = []
        for (folder, cookies) in bundle.cookies {
            let made = cookies.compactMap(\.httpCookie)
            result.cookiesMissed += cookies.count - made.count
            guard !made.isEmpty else { continue }
            let profile = profileID(folder)
            jars.append((Self.importKey(source, folder), profile, dataStore(for: profile), made))
        }
        result.cookiesMissed += bundle.cookiesMissed
        let previous = cookieImport
        cookieImport = Task {
            _ = await previous?.value
            var added = 0
            for (source, profile, store, cookies) in jars {
                // The session cookies Hop kept over a relaunch go back in first.
                await withCheckedContinuation { ready in SessionCookies.beforeLoad(in: store) { ready.resume() } }
                // Sites replace their sign-ins as you go, so once these have
                // come over, the ones in Hop are the newer ones.
                let again = library.importedSignIns[source]?.contains(profile) == true
                let new = again ? SavedCookies.missing(cookies, from: await store.httpCookieStore.allCookies()) : cookies
                for cookie in new { await store.httpCookieStore.setCookie(cookie) }
                added += new.count
                // Noted once they're all in: quitting partway, the next time is still the first.
                guard !bundle.cookiesLocked else { continue }
                library.importedSignIns[source, default: []].insert(profile)
                scheduleSave()
            }
            return added
        }
        // The browser's icons first; any site still without one is fetched.
        for (host, data) in bundle.icons { Favicons.adopt(data, host: host) }
        for tab in tabs.values where tab.favicon == nil {
            if let host = (tab.url ?? tab.pinnedURL)?.host() { tab.favicon = Favicons.cached(host: host) }
        }
        prefetchIcons()
        if let emptyStart, result.spaces > 0,
           library.browsers.allSatisfy({ $0.space(emptyStart.id)?.allTabIDs.isEmpty ?? true }),
           let first = spaces.first(where: { $0.id != emptyStart.id }) {
            switchToSpace(first)
            delete(emptyStart)
        }
        scheduleSave()
        return result
    }

    static func importKey(_ source: ImportSource, _ folder: String) -> String {
        "\(source.rawValue.lowercased()):\(folder)"
    }

    /// Where the source's main profile would go now, for the sheet to show:
    /// where it went before, or the profile you're using.
    func destination(for source: ImportSource) -> UUID {
        let key = Self.importKey(source, Self.primaryProfile(of: source, among: []))
        if let known = importedProfiles[key], profiles.contains(where: { $0.id == known }) { return known }
        return currentSpace.profileID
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

    /// Brings what's new of an imported sidebar into a space's pinned tabs:
    /// a page the space has anywhere isn't added again, and a folder goes
    /// into the folder of the same name where there is one.
    private func merge(_ nodes: [ArcSidebar.Node], into existing: [PinnedNode], of space: Space,
                       known: inout Set<String>, count: inout Int) -> [PinnedNode] {
        var out = existing
        for node in nodes {
            switch node {
            case .item(let item):
                guard known.insert(Import.pageKey(item.url)).inserted else { continue }
                let tab = BrowserTab(spaceID: space.id, url: item.url, title: item.title, pinnedURL: item.url)
                tabs[tab.id] = tab
                count += 1
                out.append(.tab(tab.id))
            case .folder(let folder):
                if let index = out.firstIndex(where: { if case .folder(let mine) = $0 { mine.name == folder.title } else { false } }),
                   case .folder(var mine) = out[index] {
                    mine.children = merge(folder.items, into: mine.children, of: space, known: &known, count: &count)
                    out[index] = .folder(mine)
                } else {
                    let children = merge(folder.items, into: [], of: space, known: &known, count: &count)
                    if !children.isEmpty { out.append(.folder(Folder(name: folder.title, isOpen: false, children: children))) }
                }
            }
        }
        return out
    }

    /// Icons for a space's favorites, asleep until opened. A page it had
    /// before (`known`, in any list) or already among them isn't added again.
    private func adoptFavorites(_ items: [ArcSidebar.Item], into space: Space, known had: Set<String>, count: inout Int) -> [UUID] {
        var known = had.union(space.favorites.compactMap { tabs[$0]?.pinnedURL.map(Import.pageKey) })
        return items.compactMap { item in
            guard known.insert(Import.pageKey(item.url)).inserted else { return nil }
            let tab = BrowserTab(spaceID: space.id, url: item.url, title: item.title, pinnedURL: item.url)
            tabs[tab.id] = tab
            count += 1
            return tab.id
        }
    }

    /// `ignoring`: the empty starting space about to be tidied away, whose name is free.
    func uniqueSpaceName(_ name: String, ignoring: Space? = nil) -> String {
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
