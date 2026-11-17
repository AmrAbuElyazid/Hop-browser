import Foundation

// The plain values Ark keeps on disk. The live objects (Browser, Space,
// BrowserTab) are built from these at launch and turned back into them to save.

nonisolated struct Profile: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
}

nonisolated enum SpaceTint: String, Codable, CaseIterable, Identifiable, Sendable {
    case blue, purple, pink, red, orange, yellow, green, teal, graphite
    var id: String { rawValue }
}

/// A folder among a space's pinned tabs. Folders nest.
nonisolated struct Folder: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var name: String
    var isOpen = true
    var children: [PinnedNode] = []
}

/// One entry in a space's pinned area: a tab, or a folder of more entries.
nonisolated enum PinnedNode: Codable, Hashable, Identifiable, Sendable {
    case tab(UUID)
    case folder(Folder)

    var id: UUID {
        switch self {
        case .tab(let id): id
        case .folder(let folder): folder.id
        }
    }
}

nonisolated struct ArchivedTab: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var url: URL
    var title: String
    var archivedAt: Date
    var spaceID: UUID
}

nonisolated struct TabRecord: Codable, Sendable {
    var id: UUID
    var spaceID: UUID
    var url: URL?
    var title: String
    /// Set while the tab is pinned: the page it goes back to.
    var pinnedURL: URL?
    var lastActive: Date
    /// WebKit's own record of the tab's back/forward list, so a restored tab
    /// can still go back.
    var interactionState: Data?
}

nonisolated struct SpaceRecord: Codable, Sendable {
    var id: UUID
    var name: String
    var tint: SpaceTint
    var profileID: UUID
    var pinned: [PinnedNode]
    var today: [UUID]
    var selectedTabID: UUID?
}

nonisolated struct Snapshot: Codable, Sendable {
    var version = 1
    var profiles: [Profile]
    var spaces: [SpaceRecord]
    var tabs: [TabRecord]
    var currentSpaceID: UUID
    var archive: [ArchivedTab]
    var settings: AppSettings
    /// Deleted profiles whose site data WebKit hasn't confirmed removing yet.
    var pendingRemovals: [UUID]?
}

// MARK: - Settings

nonisolated struct AppSettings: Codable, Equatable, Sendable {
    var searchEngine: SearchEngine = .google
    var archiveAfter: ArchiveAfter = .twelveHours
    var sleepAfter: SleepAfter = .thirtyMinutes

    init() {}

    // A setting added later must not make an older file unreadable.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        searchEngine = (try? c.decode(SearchEngine.self, forKey: .searchEngine)) ?? .google
        archiveAfter = (try? c.decode(ArchiveAfter.self, forKey: .archiveAfter)) ?? .twelveHours
        sleepAfter = (try? c.decode(SleepAfter.self, forKey: .sleepAfter)) ?? .thirtyMinutes
    }
}

nonisolated enum ArchiveAfter: String, Codable, CaseIterable, Identifiable, Sendable {
    case twelveHours, day, week, month, never
    var id: String { rawValue }

    var seconds: TimeInterval? {
        switch self {
        case .twelveHours: 12 * 3600
        case .day: 24 * 3600
        case .week: 7 * 24 * 3600
        case .month: 30 * 24 * 3600
        case .never: nil
        }
    }

    var label: String {
        switch self {
        case .twelveHours: "12 hours"
        case .day: "24 hours"
        case .week: "7 days"
        case .month: "30 days"
        case .never: "Never"
        }
    }
}

nonisolated enum SleepAfter: String, Codable, CaseIterable, Identifiable, Sendable {
    case fifteenMinutes, thirtyMinutes, hour, twoHours, never
    var id: String { rawValue }

    var seconds: TimeInterval? {
        switch self {
        case .fifteenMinutes: 15 * 60
        case .thirtyMinutes: 30 * 60
        case .hour: 3600
        case .twoHours: 2 * 3600
        case .never: nil
        }
    }

    var label: String {
        switch self {
        case .fifteenMinutes: "15 minutes"
        case .thirtyMinutes: "30 minutes"
        case .hour: "1 hour"
        case .twoHours: "2 hours"
        case .never: "Never"
        }
    }
}

nonisolated enum SearchEngine: String, Codable, CaseIterable, Identifiable, Sendable {
    case google, duckDuckGo, kagi, bing, brave, ecosia, startpage
    var id: String { rawValue }

    var name: String {
        switch self {
        case .google: "Google"
        case .duckDuckGo: "DuckDuckGo"
        case .kagi: "Kagi"
        case .bing: "Bing"
        case .brave: "Brave Search"
        case .ecosia: "Ecosia"
        case .startpage: "Startpage"
        }
    }

    func url(for query: String) -> URL? {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        let (base, parameter): (String, String) = switch self {
        case .google: ("https://www.google.com/search", "q")
        case .duckDuckGo: ("https://duckduckgo.com/", "q")
        case .kagi: ("https://kagi.com/search", "q")
        case .bing: ("https://www.bing.com/search", "q")
        case .brave: ("https://search.brave.com/search", "q")
        case .ecosia: ("https://www.ecosia.org/search", "q")
        case .startpage: ("https://www.startpage.com/sp/search", "query")
        }
        // URLQueryItem leaves "+" alone, which engines read as a space.
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=?#/")
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: "\(base)?\(parameter)=\(encoded)")
    }
}
