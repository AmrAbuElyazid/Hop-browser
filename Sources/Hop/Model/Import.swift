// Arc's sidebar reading is adapted from Search (https://github.com/driceroland/Search),
// ImportArc.swift. Copyright (c) 2026 Office Commun. MIT License; see THIRD_PARTY_NOTICES.md.

import Foundation
import SQLite3

/// A browser's sidebar: its spaces, what's pinned in each (folders kept as
/// folders, nested as they were), and the icons above them. Arc keeps it
/// in one plain JSON file, StorableSidebar.json; Dia in its bookmarks, and
/// its pinned tabs in a database only Dia can read (see DiaScripting).
nonisolated struct ArcSidebar: Equatable, Sendable {
    struct Item: Equatable, Sendable { var title: String; var url: URL }
    struct Folder: Equatable, Sendable { var title: String; var items: [Node] }
    indirect enum Node: Equatable, Sendable { case item(Item), folder(Folder) }
    struct Space: Equatable, Sendable {
        var name: String
        /// The source browser's own id for it, to place its archived tabs.
        var sourceID: String? = nil
        /// The Chromium profile folder it signs in with: "Default" or "Profile 1".
        var profile: String
        var pinned: [Node]
        /// Its own icons on top (Dia's pinned tabs), when the browser has them per space.
        var favorites: [Item] = []

        /// What it's known by in Hop, so moving over again finds it even if
        /// it was renamed to avoid a clash: Arc's id for it, or Dia's profile
        /// and space name.
        func identity(in source: ImportSource) -> String {
            "\(source.rawValue.lowercased()):" + (sourceID ?? "\(profile)/\(name)")
        }
    }
    /// Icons at the top shared by every space of a profile (Arc's
    /// favorites, Dia's), by the profile they belong to.
    var favoritesByProfile: [String: [Item]]
    var spaces: [Space]

    var pinnedCount: Int { spaces.reduce(0) { $0 + Self.count($1.pinned) } }

    /// The icons a space gets in Hop, where each space has its own: its own
    /// if the browser kept them per space, or else a copy of its profile's.
    func favorites(of space: Space) -> [Item] {
        space.favorites.isEmpty ? favoritesByProfile[space.profile] ?? [] : space.favorites
    }

    /// Profiles whose favorites no space of theirs takes in.
    var homelessFavorites: [String: [Item]] {
        let covered = Set(spaces.map(\.profile))
        return favoritesByProfile.filter { !covered.contains($0.key) && !$0.value.isEmpty }
    }

    var favoritesCount: Int {
        spaces.reduce(0) { $0 + favorites(of: $1).count } + homelessFavorites.values.reduce(0) { $0 + $1.count }
    }


    static func count(_ nodes: [Node]) -> Int {
        nodes.reduce(0) { total, node in
            switch node {
            case .item: total + 1
            case .folder(let folder): total + count(folder.items)
            }
        }
    }
}

/// A browser Hop can bring things in from.
nonisolated enum ImportSource: String, CaseIterable, Identifiable, Sendable {
    case arc = "Arc", dia = "Dia"
    var id: String { rawValue }

    /// The browser's own folder, beside Application Support's others.
    var root: URL {
        #if DEBUG
        // Test runs bring in made-up data from their own folder.
        if let base = ImportSource.testBase { return base.appendingPathComponent(rawValue) }
        if let data = ProcessInfo.processInfo.environment["HOP_DATA_DIR"],
           ProcessInfo.processInfo.environment["HOP_SCRIPT"] != nil {
            return URL(fileURLWithPath: data).appendingPathComponent("import/\(rawValue)")
        }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(rawValue)
    }

    #if DEBUG
    /// Unit tests point the sources at a folder of their own.
    nonisolated(unsafe) static var testBase: URL?
    #endif

    /// Its Chromium data folder (profiles, Local State).
    var folder: URL { root.appendingPathComponent("User Data") }

    var isInstalled: Bool { FileManager.default.fileExists(atPath: folder.path) }

    /// Arc's sidebar file sits beside its profiles.
    var sidebarFile: URL? {
        self == .arc ? root.appendingPathComponent("StorableSidebar.json") : nil
    }

    /// Its archived tabs: Arc's archive, Dia's auto-archive.
    var archiveFile: URL {
        root.appendingPathComponent(self == .arc ? "StorableArchiveItems.json" : "StorableAutoArchive.json")
    }

    /// The sidebar, whichever way the browser keeps it. `pinned`: Dia's
    /// pinned tabs by space name, as Dia reported them (see DiaScripting).
    func sidebar(pinned: [String: [ArcSidebar.Item]] = [:]) -> ArcSidebar? {
        switch self {
        case .arc: Import.arcSidebar(from: self)
        case .dia: Import.diaSidebar(from: self, pinned: pinned)
        }
    }

    /// Profile folders that have a history: "Default", "Profile 1"…
    var profiles: [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { ($0 == "Default" || $0.hasPrefix("Profile ")) &&
            FileManager.default.fileExists(atPath: folder.appendingPathComponent("\($0)/History").path) }
            .sorted()
    }

    /// The names the browser shows for its profiles ("Profile 1" → "Work"), from Local State.
    func profileNames() -> [String: String] {
        let state = folder.appendingPathComponent("Local State")
        guard let data = Import.read(state, limit: 16 << 20),
              let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cache = (top["profile"] as? [String: Any])?["info_cache"] as? [String: Any]
        else { return [:] }
        var names: [String: String] = [:]
        for (folder, info) in cache {
            guard let name = ((info as? [String: Any])?["name"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { continue }
            names[folder] = String(name.prefix(60))
        }
        return names
    }
}

nonisolated enum Import {
    /// A file's bytes, unless it's missing or bigger than any real one.
    static func read(_ url: URL, limit: Int) -> Data? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
              size.intValue <= limit else { return nil }
        return try? Data(contentsOf: url)
    }

    // MARK: Arc's sidebar

    static func arcSidebar(from source: ImportSource = .arc) -> ArcSidebar? {
        guard let file = source.sidebarFile, let data = read(file, limit: 32 << 20) else { return nil }
        return parseArc(data)
    }

    /// The file keeps everything in flat lists of an id followed by its
    /// object, joined by parentID and childrenIds. A space names its
    /// containers the same way: "pinned" is what's taken; "unpinned" is
    /// Arc's Today, which is left behind. Read as damaged files are: each
    /// item once, no deeper than 64 folders, at most 5000 tabs, http and
    /// https only, any password in an address dropped.
    static func parseArc(_ data: Data) -> ArcSidebar? {
        guard let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let containers = (top["sidebar"] as? [String: Any])?["containers"] as? [Any],
              let main = containers.compactMap({ $0 as? [String: Any] }).first(where: { $0["spaces"] != nil })
        else { return nil }

        var items: [String: [String: Any]] = [:]
        for case let item as [String: Any] in (main["items"] as? [Any]) ?? [] {
            if let id = item["id"] as? String { items[id] = item }
        }
        var taken = Set<String>()
        var total = 0
        func nodes(under id: String, depth: Int) -> [ArcSidebar.Node] {
            guard depth < 64, let children = items[id]?["childrenIds"] as? [Any] else { return [] }
            return children.compactMap { child -> ArcSidebar.Node? in
                guard let childID = child as? String, total < 5000, taken.insert(childID).inserted,
                      let item = items[childID], let data = item["data"] as? [String: Any] else { return nil }
                if let tab = data["tab"] as? [String: Any] {
                    guard let url = webAddress(tab["savedURL"] as? String) else { return nil }
                    total += 1
                    let title = named(item["title"] as? String) ?? named(tab["savedTitle"] as? String)
                        ?? url.host() ?? url.absoluteString
                    return .item(.init(title: title, url: url))
                }
                if data["list"] != nil {
                    let inside = nodes(under: childID, depth: depth + 1)
                    guard !inside.isEmpty else { return nil }
                    return .folder(.init(title: named(item["title"] as? String) ?? "Folder", items: inside))
                }
                return nil
            }
        }

        var spaces: [ArcSidebar.Space] = []
        for case let space as [String: Any] in (main["spaces"] as? [Any]) ?? [] {
            let pinned = container("pinned", in: space["newContainerIDs"] as? [Any])
                ?? container("pinned", in: space["containerIDs"] as? [Any])
            spaces.append(.init(name: named(space["title"] as? String) ?? "Space",
                                sourceID: space["id"] as? String,
                                profile: profileName(space["profile"]),
                                pinned: pinned.map { nodes(under: $0, depth: 0) } ?? []))
        }

        // The favorites: a profile followed by its container's id.
        var favorites: [String: [ArcSidebar.Item]] = [:]
        let tops = (main["topAppsContainerIDs"] as? [Any]) ?? []
        for (index, entry) in tops.enumerated() where !(entry is String) {
            guard index + 1 < tops.count, let id = tops[index + 1] as? String else { continue }
            let profile = profileName(entry)
            for case .item(let item) in nodes(under: id, depth: 0) { favorites[profile, default: []].append(item) }
        }
        return ArcSidebar(favoritesByProfile: favorites, spaces: spaces)
    }

    /// The id after `label` in a space's containers; Arc has written the
    /// label as a string and, lately, as an object keyed by it.
    private static func container(_ label: String, in list: [Any]?) -> String? {
        guard let list else { return nil }
        for (index, entry) in list.enumerated() where index + 1 < list.count {
            if (entry as? String) == label || (entry as? [String: Any])?[label] != nil, let id = list[index + 1] as? String {
                return id
            }
        }
        return nil
    }

    /// {"default": {}} or {"custom": {"_0": {"directoryBasename": "Profile 1"}}}.
    private static func profileName(_ value: Any?) -> String {
        guard let custom = (value as? [String: Any])?["custom"] as? [String: Any] else { return "Default" }
        let inner = (custom["_0"] as? [String: Any]) ?? custom
        return (inner["directoryBasename"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Default"
    }

    /// The same page however a browser wrote it down: "http://gmail.com/"
    /// and "http://gmail.com", or "www.notion.so" and "notion.so", agree.
    nonisolated static func pageKey(_ url: URL) -> String {
        var host = url.host()?.lowercased() ?? ""
        if host.hasPrefix("www.") { host.removeFirst(4) }
        let scheme = url.scheme?.lowercased()
        let standard = url.port == nil || (scheme == "https" && url.port == 443) || (scheme == "http" && url.port == 80)
        var path = url.path()
        while path.hasSuffix("/") { path.removeLast() }
        return host + (standard ? "" : ":\(url.port!)") + path + (url.query().map { "?" + $0 } ?? "")
            + (url.fragment().map { $0.isEmpty ? "" : "#" + $0 } ?? "")
    }

    nonisolated static func webAddress(_ text: String?) -> URL? {
        guard let text, var parts = URLComponents(string: text),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        parts.user = nil
        parts.password = nil
        return parts.url
    }

    private static func named(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(300))
    }

    // MARK: Dia's sidebar

    /// Dia keeps its sidebar in each profile's bookmarks bar: a "Favorites"
    /// folder for icons every space shows, then a folder per space holding
    /// its folders and links (nested, though Dia shows them one level deep).
    /// Links loose in the bar go with the first space. Each space's pinned
    /// tabs, the rest of the icons on top, Dia keeps elsewhere; `pinned`
    /// has them by space name, favorites included, in Dia's order.
    static func diaSidebar(from source: ImportSource = .dia, pinned: [String: [ArcSidebar.Item]] = [:]) -> ArcSidebar? {
        var favorites: [String: [ArcSidebar.Item]] = [:]
        var spaces: [ArcSidebar.Space] = []
        let names = source.profileNames()
        // Dia says which space a pinned tab is in, not which profile. Each
        // space name's profiles, from their folders (empty ones too, which
        // come over as nothing but still say whose the space is): a name
        // that isn't one profile's alone gets no pinned tabs, rather than a guess.
        var owners: [String: Set<String>] = [:]
        for profile in source.profiles {
            for name in spaceFolderNames(from: source, profile: profile) { owners[name, default: []].insert(profile) }
        }
        func owner(of name: String) -> String? {
            if let mine = owners[name] { return mine.count == 1 ? mine.first : nil }
            return source.profiles.count == 1 ? source.profiles.first : nil
        }
        for profile in source.profiles {
            let bar = bookmarksBar(from: source, profile: profile)
            guard !bar.isEmpty else { continue }
            var loose: [ArcSidebar.Node] = []
            var mine: [ArcSidebar.Space] = []
            for node in bar {
                switch node {
                case .folder(let folder) where folder.title.lowercased() == "favorites":
                    favorites[profile, default: []] += folder.items.flatMap(items)
                case .folder(let folder):
                    mine.append(.init(name: folder.title, profile: profile, pinned: folder.items,
                                      favorites: owner(of: folder.title) == profile ? pinned[folder.title] ?? [] : []))
                case .item:
                    loose.append(node)
                }
            }
            if !loose.isEmpty {
                if mine.isEmpty {
                    mine.append(.init(name: names[profile] ?? "Dia", profile: profile, pinned: loose))
                } else {
                    mine[0].pinned += loose
                }
            }
            spaces += mine
        }
        // A space with pinned tabs but no links of its own: its empty folder
        // says whose it is, or Dia has only one profile.
        let named = Set(spaces.map(\.name))
        for (name, items) in pinned.sorted(by: { $0.key < $1.key }) where !named.contains(name) && !items.isEmpty {
            if let profile = owner(of: name) { spaces.append(.init(name: name, profile: profile, pinned: [], favorites: items)) }
        }
        guard !spaces.isEmpty || !favorites.isEmpty else { return nil }
        return ArcSidebar(favoritesByProfile: favorites, spaces: spaces)
    }

    /// The names of the space folders in a profile's bookmarks bar, empty ones included.
    private static func spaceFolderNames(from source: ImportSource, profile: String) -> [String] {
        let file = source.folder.appendingPathComponent("\(profile)/Bookmarks")
        guard let data = read(file, limit: 32 << 20),
              let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let bar = (top["roots"] as? [String: Any])?["bookmark_bar"] as? [String: Any] else { return [] }
        return ((bar["children"] as? [Any]) ?? []).compactMap { child in
            guard let child = child as? [String: Any], child["type"] as? String == "folder" else { return nil }
            let name = named(child["name"] as? String) ?? "Folder"
            return name.lowercased() == "favorites" ? nil : name
        }
    }

    /// Every page in nodes, folders flattened.
    private static func items(_ node: ArcSidebar.Node) -> [ArcSidebar.Item] {
        switch node {
        case .item(let item): [item]
        case .folder(let folder): folder.items.flatMap(items)
        }
    }

    // MARK: Archived tabs

    struct ArchivedItem: Equatable, Sendable {
        var url: URL
        var title: String
        var archivedAt: Date
        /// The source's id for the space it was in, when known.
        var space: String?
        /// The source's profile folder it was in, when known (Dia's archive says).
        var profile: String? = nil
    }

    /// Archived tabs, newest first, at most `limit` of them.
    static func archive(from source: ImportSource, limit: Int = 500) -> [ArchivedItem] {
        guard let data = read(source.archiveFile, limit: 64 << 20),
              let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        var found: [ArchivedItem] = []
        switch source {
        case .arc:
            // {"items": [id, {archivedAt, source: {space: {_0}}, sidebarItem: {data: {tab: {savedURL, savedTitle}}}}, …]}
            for case let item as [String: Any] in (top["items"] as? [Any]) ?? [] {
                guard let tab = ((item["sidebarItem"] as? [String: Any])?["data"] as? [String: Any])?["tab"] as? [String: Any],
                      let url = webAddress(tab["savedURL"] as? String) else { continue }
                let space = ((item["source"] as? [String: Any])?["space"] as? [String: Any])?["_0"] as? String
                found.append(.init(url: url, title: named(tab["savedTitle"] as? String) ?? url.host() ?? url.absoluteString,
                                   archivedAt: date(item["archivedAt"]), space: space))
            }
        case .dia:
            // {"containers": [{"archivedTabs": [{url, title, archiveDate, spaceID}], "id": {...}}]}
            for case let container as [String: Any] in (top["containers"] as? [Any]) ?? [] {
                let profile = ((container["id"] as? [String: Any])?["profile"] as? [String: Any])?["_0"] as? String
                for case let tab as [String: Any] in (container["archivedTabs"] as? [Any]) ?? [] {
                    guard let url = webAddress(tab["url"] as? String) else { continue }
                    found.append(.init(url: url, title: named(tab["title"] as? String) ?? url.host() ?? url.absoluteString,
                                       archivedAt: date(tab["archiveDate"]), space: tab["spaceID"] as? String, profile: profile))
                }
            }
        }
        return Array(found.sorted { $0.archivedAt > $1.archivedAt }.prefix(limit))
    }

    /// The Browser Company writes dates as seconds since 2001 (Apple's
    /// reference date); a number that large is taken as seconds since 1970.
    private static func date(_ value: Any?) -> Date {
        guard let seconds = (value as? NSNumber)?.doubleValue, seconds > 0 else { return .distantPast }
        return seconds > 1_500_000_000 ? Date(timeIntervalSince1970: seconds) : Date(timeIntervalSinceReferenceDate: seconds)
    }

    // MARK: Databases

    /// A copy of another browser's database to read: that browser keeps its
    /// own open and locked. Its log goes with it, since while the browser
    /// runs its latest changes (pages just visited, a password just saved)
    /// are there and not yet in the file. Opened writable, being Hop's own
    /// copy, so SQLite can take the log in. `removeCopy` when done.
    nonisolated static func copyOfDatabase(_ original: URL, named prefix: String) -> URL? {
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString).sqlite")
        guard (try? FileManager.default.copyItem(at: original, to: copy)) != nil else { return nil }
        for suffix in ["-wal", "-shm"] where FileManager.default.fileExists(atPath: original.path + suffix) {
            try? FileManager.default.copyItem(atPath: original.path + suffix, toPath: copy.path + suffix)
        }
        return copy
    }

    nonisolated static func removeCopy(_ copy: URL) {
        for suffix in ["", "-wal", "-shm", "-journal"] { try? FileManager.default.removeItem(atPath: copy.path + suffix) }
    }

    // MARK: History

    /// A Chromium profile's history: the most recently visited http and
    /// https pages, newest first. Read from a copy, since the browser keeps
    /// its own open and locked.
    nonisolated static func history(from source: ImportSource, profile: String, limit: Int = 20_000) -> [HistoryEntry] {
        let original = source.folder.appendingPathComponent("\(profile)/History")
        guard let copy = copyOfDatabase(original, named: "hop-import") else { return [] }
        defer { removeCopy(copy) }

        var db: OpaquePointer?
        guard sqlite3_open_v2(copy.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return []
        }
        defer { sqlite3_close(db) }
        let query = "SELECT url, title, visit_count, last_visit_time FROM urls WHERE hidden = 0 ORDER BY last_visit_time DESC LIMIT \(limit)"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }

        var entries: [HistoryEntry] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let raw = sqlite3_column_text(statement, 0),
                  let url = webAddress(String(cString: raw)).flatMap(HistoryStore.key) else { continue }
            let title = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
            let visits = max(1, Int(sqlite3_column_int64(statement, 2)))
            // Microseconds since 1601.
            let microseconds = Double(sqlite3_column_int64(statement, 3))
            let date = Date(timeIntervalSince1970: microseconds / 1_000_000 - 11_644_473_600)
            entries.append(HistoryEntry(url: url, title: String(title.prefix(300)), lastVisit: date, visits: visits))
        }
        return entries
    }

    // MARK: Bookmarks

    /// A Chromium profile's bookmarks bar, folders kept.
    static func bookmarksBar(from source: ImportSource, profile: String) -> [ArcSidebar.Node] {
        let file = source.folder.appendingPathComponent("\(profile)/Bookmarks")
        guard let data = read(file, limit: 32 << 20),
              let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let bar = (top["roots"] as? [String: Any])?["bookmark_bar"] as? [String: Any] else { return [] }
        var total = 0
        func nodes(_ folder: [String: Any], depth: Int) -> [ArcSidebar.Node] {
            guard depth < 64 else { return [] }
            return ((folder["children"] as? [Any]) ?? []).compactMap { child in
                guard let child = child as? [String: Any], total < 5000 else { return nil }
                if child["type"] as? String == "folder" {
                    let inside = nodes(child, depth: depth + 1)
                    return inside.isEmpty ? nil : .folder(.init(title: named(child["name"] as? String) ?? "Folder", items: inside))
                }
                guard let url = webAddress(child["url"] as? String) else { return nil }
                total += 1
                return .item(.init(title: named(child["name"] as? String) ?? url.host() ?? url.absoluteString, url: url))
            }
        }
        return nodes(bar, depth: 0)
    }
}
