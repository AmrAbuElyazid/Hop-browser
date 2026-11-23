import Foundation

// The plain values Hop keeps on disk. The live objects (Browser, Space,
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

/// Two tabs of a space shown side by side.
nonisolated struct SplitRecord: Codable, Equatable, Sendable {
    var tabIDs: [UUID]
    /// How much of the width the first one has.
    var fraction: Double = 0.5
}

nonisolated struct SpaceRecord: Codable, Sendable {
    var id: UUID
    var name: String
    var tint: SpaceTint
    var profileID: UUID
    var pinned: [PinnedNode]
    var today: [UUID]
    var selectedTabID: UUID?
    var split: SplitRecord?
    /// The space's own favorites (older files kept them per profile; see Snapshot).
    var favorites: [UUID]? = nil
    /// Tabs you've been on, most recent first.
    var recent: [UUID]? = nil
    /// The browser space it was brought over from.
    var source: String? = nil
}

/// What's remembered for one site (its host, without "www.").
nonisolated struct SitePrefs: Codable, Equatable, Sendable {
    /// The ad blocker is off here: a checkout or video it broke.
    var blockerOff = false
    /// The page zoom, when not 100%.
    var zoom: Double?
    /// Answers to the site asking for these; nil asks.
    var camera: Bool?
    var microphone: Bool?
    var location: Bool?
    /// Don't offer to save passwords here.
    var neverSavePasswords = false

    var isEmpty: Bool { self == SitePrefs() }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        blockerOff = (try? c.decode(Bool.self, forKey: .blockerOff)) ?? false
        zoom = try? c.decode(Double.self, forKey: .zoom)
        camera = try? c.decode(Bool.self, forKey: .camera)
        microphone = try? c.decode(Bool.self, forKey: .microphone)
        location = try? c.decode(Bool.self, forKey: .location)
        neverSavePasswords = (try? c.decode(Bool.self, forKey: .neverSavePasswords)) ?? false
    }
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
    var sites: [String: SitePrefs]?
    /// Favorites as older versions kept them: per profile, by profile id.
    /// Read once and given to spaces; never written now.
    var favorites: [String: [UUID]]? = nil
    /// Which Hop profile each browser profile was brought into.
    var importedProfiles: [String: UUID]? = nil
    /// The other main windows open at quit, opened again at launch.
    var windows: [WindowRecord]? = nil
}

/// A main window other than the first: what's its own. Spaces, pinned tabs
/// and favorites are everyone's and saved once, above.
nonisolated struct WindowRecord: Codable, Sendable {
    var id: UUID
    var currentSpaceID: UUID
    var spaces: [WindowSpaceRecord]
    /// Its unpinned tabs, in every space.
    var tabs: [TabRecord]
}

/// A space as one window has it: its Today, and where it was.
nonisolated struct WindowSpaceRecord: Codable, Sendable {
    var id: UUID
    var today: [UUID]
    var selectedTabID: UUID?
    var split: SplitRecord?
    var recent: [UUID]
}

// MARK: - Settings

nonisolated struct AppSettings: Codable, Equatable, Sendable {
    var searchEngine: SearchEngine = .google
    var archiveAfter: ArchiveAfter = .twelveHours
    var sleepAfter: SleepAfter = .thirtyMinutes
    /// Sends what's typed in the command bar to the search engine for suggestions.
    var searchSuggestions = true
    /// Fills in a site you visit often as you type its name.
    var completeAddresses = true
    var blockAds = true
    var sidebarWidth: Double = 256
    /// A playing video floats in picture in picture when you leave its tab.
    var floatVideos = true
    /// A pinned tab's links to other sites open in Peek, as in Arc.
    var peekFromPins = true
    var readerFontSize = 19
    /// Links from other apps open in a small window (Little Hop), as in Arc.
    var littleHop = true

    static let narrowestSidebar: Double = 220
    static let widestSidebar: Double = 420

    init() {}

    enum CodingKeys: String, CodingKey {
        case searchEngine, archiveAfter, sleepAfter, searchSuggestions, completeAddresses,
             blockAds, sidebarWidth, floatVideos, peekFromPins, readerFontSize, littleHop
    }

    /// Key used before the internal rename from Ark to Hop, still read from older state.json files.
    private enum LegacyKeys: String, CodingKey {
        case littleArk
    }

    // A setting added later must not make an older file unreadable.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        searchEngine = (try? c.decode(SearchEngine.self, forKey: .searchEngine)) ?? .google
        archiveAfter = (try? c.decode(ArchiveAfter.self, forKey: .archiveAfter)) ?? .twelveHours
        sleepAfter = (try? c.decode(SleepAfter.self, forKey: .sleepAfter)) ?? .thirtyMinutes
        searchSuggestions = (try? c.decode(Bool.self, forKey: .searchSuggestions)) ?? true
        completeAddresses = (try? c.decode(Bool.self, forKey: .completeAddresses)) ?? true
        blockAds = (try? c.decode(Bool.self, forKey: .blockAds)) ?? true
        floatVideos = (try? c.decode(Bool.self, forKey: .floatVideos)) ?? true
        peekFromPins = (try? c.decode(Bool.self, forKey: .peekFromPins)) ?? true
        readerFontSize = min(30, max(13, (try? c.decode(Int.self, forKey: .readerFontSize)) ?? 19))
        littleHop = (try? c.decode(Bool.self, forKey: .littleHop))
            ?? (try? legacy.decode(Bool.self, forKey: .littleArk))
            ?? true
        sidebarWidth = min(AppSettings.widestSidebar, max(AppSettings.narrowestSidebar,
                           (try? c.decode(Double.self, forKey: .sidebarWidth)) ?? 256))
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
