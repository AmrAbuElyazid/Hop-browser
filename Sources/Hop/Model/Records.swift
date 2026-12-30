import Foundation
import HopAgent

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

/// Two or more tabs of a space shown side by side (up to `maxPanes`).
nonisolated struct SplitRecord: Codable, Equatable, Sendable, Identifiable {
    static let maxPanes = 3

    var id: UUID
    /// Panes in display order, leading → trailing (2...maxPanes).
    var tabIDs: [UUID]
    /// Fraction of available width for each pane; matches `tabIDs.count` and sums to 1.
    var widths: [Double]

    /// Leading pane's width, convenient for 2-pane splits.
    var fraction: Double { widths.first ?? 0.5 }

    init(id: UUID = UUID(), tabIDs: [UUID], widths: [Double]? = nil) {
        self.id = id
        self.tabIDs = tabIDs
        self.widths = Self.normalizedWidths(widths, count: tabIDs.count)
    }

    static func normalizedWidths(_ widths: [Double]?, count: Int) -> [Double] {
        guard count > 0 else { return [] }
        let equal = Array(repeating: 1.0 / Double(count), count: count)
        guard let widths, widths.count == count, widths.allSatisfy({ $0.isFinite && $0 > 0 }) else { return equal }
        let sum = widths.reduce(0, +)
        guard sum > 0 else { return equal }
        let minWidth = min(0.2, 0.5 / Double(count))
        let clamped = widths.map { max(minWidth, $0 / sum) }
        let total = clamped.reduce(0, +)
        return clamped.map { $0 / total }
    }

    enum CodingKeys: String, CodingKey { case id, tabIDs, widths }
    private enum LegacyKeys: String, CodingKey { case fraction }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        tabIDs = (try? c.decode([UUID].self, forKey: .tabIDs)) ?? []
        if let decoded = try? c.decode([Double].self, forKey: .widths), decoded.count == tabIDs.count {
            widths = Self.normalizedWidths(decoded, count: tabIDs.count)
        } else if tabIDs.count == 2, let f = try? legacy.decode(Double.self, forKey: .fraction), f.isFinite {
            let clamped = min(0.8, max(0.2, f))
            widths = [clamped, 1 - clamped]
        } else {
            widths = Self.normalizedWidths(nil, count: tabIDs.count)
        }
    }
}

nonisolated struct SpaceRecord: Codable, Sendable {
    var id: UUID
    var name: String
    var tint: SpaceTint
    var profileID: UUID
    var pinned: [PinnedNode]
    var today: [UUID]
    var selectedTabID: UUID?
    /// Legacy single split from 0.2.x files; read as a fallback, never written now.
    var split: SplitRecord? = nil
    /// Multiple splits in this space, this window's own.
    var splits: [SplitRecord]? = nil
    /// The space's own favorites (older files kept them per profile; see Snapshot).
    var favorites: [UUID]? = nil
    /// Tabs you've been on, most recent first.
    var recent: [UUID]? = nil
    /// The browser space it was brought over from.
    var source: String? = nil

    var resolvedSplits: [SplitRecord] {
        splits ?? split.map { [$0] } ?? []
    }
}

/// What's remembered for one site (its host, without "www.").
nonisolated struct SitePrefs: Codable, Equatable, Sendable {
    /// The ad blocker is off here: a checkout or video it broke.
    var blockerOff = false
    /// The page zoom, when not the default (see AppSettings.defaultZoom).
    var zoom: Double?
    /// Answers to the site asking for these; nil asks.
    var camera: Bool?
    var microphone: Bool?
    var location: Bool?
    /// Whether its pages may save files on their own; nil asks.
    var downloads: Bool?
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
        downloads = try? c.decode(Bool.self, forKey: .downloads)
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
    /// Which Hop profiles each browser profile's sign-ins were brought into.
    /// Nil in a file from before Hop noted it.
    var importedSignIns: [String: Set<UUID>]? = nil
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
    /// Legacy single split from 0.2.x files; read as a fallback, never written now.
    var split: SplitRecord? = nil
    var splits: [SplitRecord]? = nil
    var recent: [UUID]

    var resolvedSplits: [SplitRecord] {
        splits ?? split.map { [$0] } ?? []
    }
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
    /// The zoom of every site without one of its own.
    var defaultZoom: Double = 1
    /// Text selected on a page with the mouse is copied (see CopyOnSelect).
    var copyOnSelect = false
    var sidebarWidth: Double = 256
    /// A playing video floats in picture in picture when you leave its tab.
    var floatVideos = true
    /// A pinned tab's links to other sites open in Peek, as in Arc.
    var peekFromPins = true
    var readerFontSize = 19
    /// Links from other apps open in a small window (Little Hop), as in Arc.
    var littleHop = true
    /// Open PDFs in Hop's native PDFKit viewer (false falls back to WebKit's viewer).
    var pdfViewer = true
    /// Show JSON in Hop's viewer: a tree, with find, paths and copying.
    var jsonViewer = true
    /// ⌘Q quits only when held or pressed twice (see QuitGuard).
    var holdToQuit = true
    /// Where downloads go, as in Safari's General settings.
    var downloadLocation: DownloadLocation = .downloads
    /// The folder last picked with Other…, kept while another choice is in use.
    var downloadFolder: String? = nil
    /// Shortcuts set in place of the defaults, as ShortcutMap keeps them.
    var shortcuts: [String: String] = [:]
    /// Safari-style autoplay policy: Stop Media with Sound by default so
    /// background tabs never hijack AirPods / Now Playing.
    var autoplay: AutoplayPolicy = .stopWithSound
    /// Keep AirPods / Play key bound to the last paused tab even when Hop is
    /// in the background instead of handing them back after 10 seconds.
    var keepsMediaKeys = false
    /// Show a compact audio mini-player at the bottom of the sidebar while a
    /// background tab plays sound.
    var showsMiniPlayer = true
    /// Opt-in live AI agent control over a private local Unix socket (off by default).
    var agentEnabled = false
    /// Default access scope offered when a local agent requests a live Hop session.
    var agentDefaultScope: AgentLiveScope = .agentSpace
    /// Whether live agent sessions default to permitting arbitrary JS `eval`.
    var agentAllowEval = false
    /// Domains that live agents may never navigate to (main frame, iframes, popups).
    /// Added with `blockAgentDomain`; an older Hop kept some in forms that `AgentDomain` still has to read.
    var agentDeniedDomains: [String] = []
    /// Dedicated Hop-owned profile UUID created for the isolated Agent Space (never matches user profiles by name).
    var agentProfileID: UUID? = nil

    static let narrowestSidebar: Double = 220
    static let widestSidebar: Double = 420
    static let zoomRange: ClosedRange<Double> = 0.5...3
    /// The default zooms Settings offers. Zoom In and Out go by 10 points, so
    /// only multiples of 10 always pass through 100% and back to the default.
    static let zoomLevels = [0.5, 0.6, 0.7, 0.8, 0.9, 1, 1.1, 1.2, 1.3, 1.4, 1.5, 2, 2.5, 3]

    init() {}

    enum CodingKeys: String, CodingKey {
        case searchEngine, archiveAfter, sleepAfter, searchSuggestions, completeAddresses,
             blockAds, defaultZoom, copyOnSelect, sidebarWidth, floatVideos, peekFromPins, readerFontSize, littleHop, pdfViewer, jsonViewer,
             holdToQuit, downloadLocation, downloadFolder, shortcuts, autoplay, keepsMediaKeys, showsMiniPlayer,
             agentEnabled, agentDefaultScope, agentAllowEval, agentDeniedDomains, agentProfileID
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
        defaultZoom = min(AppSettings.zoomRange.upperBound, max(AppSettings.zoomRange.lowerBound,
                          (try? c.decode(Double.self, forKey: .defaultZoom)) ?? 1))
        copyOnSelect = (try? c.decode(Bool.self, forKey: .copyOnSelect)) ?? false
        floatVideos = (try? c.decode(Bool.self, forKey: .floatVideos)) ?? true
        peekFromPins = (try? c.decode(Bool.self, forKey: .peekFromPins)) ?? true
        readerFontSize = min(30, max(13, (try? c.decode(Int.self, forKey: .readerFontSize)) ?? 19))
        littleHop = (try? c.decode(Bool.self, forKey: .littleHop))
            ?? (try? legacy.decode(Bool.self, forKey: .littleArk))
            ?? true
        pdfViewer = (try? c.decode(Bool.self, forKey: .pdfViewer)) ?? true
        jsonViewer = (try? c.decode(Bool.self, forKey: .jsonViewer)) ?? true
        holdToQuit = (try? c.decode(Bool.self, forKey: .holdToQuit)) ?? true
        downloadLocation = (try? c.decode(DownloadLocation.self, forKey: .downloadLocation)) ?? .downloads
        downloadFolder = (try? c.decode(String.self, forKey: .downloadFolder)).flatMap { $0.hasPrefix("/") ? $0 : nil }
        shortcuts = (try? c.decode([String: String].self, forKey: .shortcuts)) ?? [:]
        autoplay = (try? c.decode(AutoplayPolicy.self, forKey: .autoplay)) ?? .stopWithSound
        keepsMediaKeys = (try? c.decode(Bool.self, forKey: .keepsMediaKeys)) ?? false
        showsMiniPlayer = (try? c.decode(Bool.self, forKey: .showsMiniPlayer)) ?? true
        agentEnabled = (try? c.decode(Bool.self, forKey: .agentEnabled)) ?? false
        agentDefaultScope = (try? c.decode(AgentLiveScope.self, forKey: .agentDefaultScope)) ?? .agentSpace
        agentAllowEval = (try? c.decode(Bool.self, forKey: .agentAllowEval)) ?? false
        agentDeniedDomains = (try? c.decode([String].self, forKey: .agentDeniedDomains)) ?? []
        agentProfileID = try? c.decode(UUID.self, forKey: .agentProfileID)
        sidebarWidth = min(AppSettings.widestSidebar, max(AppSettings.narrowestSidebar,
                           (try? c.decode(Double.self, forKey: .sidebarWidth)) ?? 256))
    }

    /// Adds what someone typed to Blocked Domains, once. False when it names no domain.
    mutating func blockAgentDomain(_ typed: String) -> Bool {
        guard let domain = AgentDomain.rule(from: typed) else { return false }
        if !agentDeniedDomains.contains(where: { AgentDomain.rule(from: $0) == domain }) {
            agentDeniedDomains.append(domain)
            // In the order they read, not by the `xn--…` they're kept as.
            func shown(_ kept: String) -> String { AgentDomain.rule(from: kept).map(AgentDomain.displayName) ?? kept }
            agentDeniedDomains.sort { shown($0).localizedStandardCompare(shown($1)) == .orderedAscending }
        }
        return true
    }
}

/// Settings › General › File download location.
nonisolated enum DownloadLocation: String, Codable, Sendable {
    /// ~/Downloads.
    case downloads
    /// The folder in `AppSettings.downloadFolder`.
    case folder
    /// A save panel for each download, to pick its folder and name.
    case ask
}

nonisolated enum AutoplayPolicy: String, Codable, CaseIterable, Identifiable, Sendable {
    case stopWithSound, never, allowAll
    var id: String { rawValue }

    var label: String {
        switch self {
        case .stopWithSound: "Stop Media with Sound"
        case .never: "Never Auto-Play"
        case .allowAll: "Allow All Auto-Play"
        }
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
