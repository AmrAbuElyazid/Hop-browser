import AppKit
import SwiftUI
import Translation
import WebKit

enum CommandBarMode: Hashable {
    /// ⌘T: whatever is chosen opens in a new tab.
    case newTab
    /// ⌘L: whatever is chosen replaces the current tab's page.
    case editCurrent
    /// ⌃⇧=: whatever is chosen opens in a split pane (or replaces `replacing`).
    case split(replacing: UUID? = nil)

    var isSplit: Bool {
        if case .split = self { true } else { false }
    }
}

/// Where a dragged sidebar item lands.
enum DropTarget: Equatable {
    /// Next to another item, at its level.
    case before(UUID), after(UUID)
    /// Inside a folder: at the end, or first.
    case into(UUID), firstIn(UUID)
    case pinnedEnd, todayStart

    var anchor: UUID? {
        switch self {
        case .before(let id), .after(let id), .into(let id), .firstIn(let id): id
        case .pinnedEnd, .todayStart: nil
        }
    }
}

/// Everything a main window shows, and every change to it. What every
/// window shares lives in its Library (see Library).
///
/// Observation is per property: a row reads its own tab's title, so a ticking
/// title redraws that row and nothing else.
@Observable
final class Browser {
    /// This window's copies of the spaces: their shared parts kept in step
    /// with the other windows', their Today and selection its own.
    var spaces: [Space] {
        didSet {
            for space in spaces where space.owner == nil { space.owner = self }
            if !receiving { library.spacesChanged(in: self) }
        }
    }
    var tabs: [UUID: BrowserTab]
    var currentSpaceID: UUID
    let library: Library
    /// The window's id; the first window's is its own.
    let windowID: UUID
    /// Taking in another window's change, which isn't passed on again.
    @ObservationIgnored var receiving = false

    // Shared by every window: kept in the library.
    var profiles: [Profile] {
        get { library.profiles }
        set { library.profiles = newValue }
    }
    var archive: [ArchivedTab] {
        get { library.archive }
        set { library.archive = newValue }
    }
    var settings: AppSettings {
        get { library.settings }
        set { library.settings = newValue }
    }
    /// Per-site choices: blocker, zoom, camera and microphone.
    var sites: [String: SitePrefs] {
        get { library.sites }
        set { library.sites = newValue }
    }
    /// Which Hop profile each browser profile was brought into ("dia:Profile 2").
    var importedProfiles: [String: UUID] {
        get { library.importedProfiles }
        set { library.importedProfiles = newValue }
    }
    var downloads: DownloadManager { library.downloads }
    /// Non-private live agent server (always `nil` in Private windows or when disabled).
    var liveAgentServer: LiveAgentServer? { isPrivate ? nil : library.liveAgentServer }

    func agents(on tab: BrowserTab) -> TabAgents? {
        liveAgentServer?.agents(on: tab, in: self)
    }

    func isAgentControlled(_ tab: BrowserTab) -> Bool {
        liveAgentServer?.isTabControlled(tab, in: self) ?? false
    }

    // On screen right now; never saved.
    var commandBar: CommandBarMode? {
        didSet { if commandBar == nil, oldValue != nil { focusPage() } }
    }
    var findVisible = false {
        didSet {
            if !findVisible {
                allPages.forEach {
                    $0.pdfViewer?.clearFind()
                    $0.jsonViewer?.clearFind()
                }
                // A search still running isn't for the bar's next opening.
                findGeneration += 1
                expectedMatch = nil
                findCount = nil
                if oldValue { focusPage() }
            }
        }
    }
    /// The page the find bar was opened for: it shows over that one only.
    private(set) var findTabID: UUID?
    /// Goes up each time Find is asked for with its bar already open.
    private(set) var findRequests = 0
    var findQuery = ""
    var findMissed = false
    /// Which match that search is on, of how many, once they're counted.
    private(set) var findCount: FindCount?
    /// Goes up with each search for the bar, and as what it said stops being
    /// true: an answer to an earlier one is dropped.
    @ObservationIgnored private(set) var findGeneration = 0
    /// The search `findCount` is for.
    @ObservationIgnored private(set) var countedSearch = 0
    /// Where the next search for the same words is expected to land, for
    /// matches WebKit can't tell apart (see FindCounter).
    @ObservationIgnored private var expectedMatch: (query: String, count: FindCount)?
    var sidebarVisible = true
    /// The sidebar showing over the page while hidden, from hovering the window's edge.
    var sidebarPeeking = false
    /// The sidebar wears its floating look (a card with a shadow): from
    /// when it peeks until it's kept open, so a peek slides away as the card
    /// it was, and a kept-open sidebar slides away as it was.
    var sidebarFloating = false
    /// A tab that just opened at the end of Today, until the sidebar has
    /// scrolled to it.
    var arrivingTabID: UUID?
    var renamingFolderID: UUID? {
        didSet { if renamingFolderID == nil, oldValue != nil { focusPage() } }
    }
    var editingSpaceID: UUID?
    var creatingSpace = false
    /// The import sheet is open.
    var importing = false
    /// The Library (archive and history) is open.
    var showingLibrary = false
    /// Edit › Find over the Library: its search field takes the typing.
    private(set) var libraryFindRequests = 0
    func findInLibrary() { libraryFindRequests += 1 }
    /// A link open in Peek, over the page (see Browser+Peek).
    var peek: BrowserTab? {
        didSet { if (peek == nil) != (oldValue == nil) { coverPages(peek != nil) } }
    }
    /// The pages a peek covers, ignoring the pointer until it closes.
    @ObservationIgnored var coveredPages = NSHashTable<WKWebView>.weakObjects()
    /// Little Hop windows' tabs, by window id (see Browser+Little).
    var littleTabs: [UUID: BrowserTab] = [:]
    /// The Little Hop window in front, whose page the page commands act on.
    var activeLittleID: UUID? {
        didSet {
            if let activeLittleID { flushPendingTranslations(for: [activeLittleID]) }
        }
    }
    /// ⌃Tab held: the recent tabs and the one chosen (see Browser+Switcher).
    var switcher: Switcher?
    /// The article in front, in Reader.
    var reader: ReaderPage? {
        didSet { if reader != oldValue { [reader, oldValue].forEach { forgetFindAnswer(over: $0?.tabID) } } }
    }
    /// The page's HTML in front, in View Page Source.
    var source: SourcePage? {
        didSet { if source != oldValue { [source, oldValue].forEach { forgetFindAnswer(over: $0?.tabID) } } }
    }
    /// The page macOS is being asked about: whether its languages may be
    /// downloaded. The window showing it asks (see `translationRequest(in:)`).
    var translationConsent: TranslationConsent?
    /// Pages waiting for the same: one is asked about at a time.
    @ObservationIgnored var consentsWaiting: [TranslationConsent] = []
    /// Counts Reader and Source requests: only the last one asked for shows.
    @ObservationIgnored var pageViewRequest = 0
    /// The password card over the page, if it's offering something.
    var passwordOffer: PasswordOffer? {
        didSet { if passwordOffer == nil { passwordSaveFailed = false } }
    }
    /// The page that card is for: it shows over that one only (see `offersPassword`).
    var passwordTabID: UUID?
    /// The Keychain refused the last save; the card says so.
    var passwordSaveFailed = false
    /// A page's question on a card over it (camera, location, another app).
    var pageQuestion: PageQuestion?
    /// Waiting for that question's answer.
    @ObservationIgnored var questionReply: CheckedContinuation<PageAnswer, Never>?
    @ObservationIgnored var fillTarget: FillTarget?
    /// Reader's and View Page Source's own views, for Find and Print.
    @ObservationIgnored weak var readerWebView: WKWebView?
    @ObservationIgnored weak var sourceWebView: WKWebView?
    @ObservationIgnored var hidingFillOffer: Task<Void, Never>?
    /// A tab or folder is being dragged in the sidebar.
    var sidebarDragging = false
    /// The last move-over's cookies, still going into WebKit, and how many went in.
    @ObservationIgnored var cookieImport: Task<Int, Never>?
    /// Opens Hop's other windows (Little Hop, private); its window sets it.
    @ObservationIgnored var openWindow: OpenWindowAction?
    /// The window this browser shows in, from when it's shown.
    /// When housekeeping last saved with nothing changed (see runHousekeeping).
    @ObservationIgnored private var lastRoutineSave = Date.now
    @ObservationIgnored weak var window: NSWindow? {
        didSet {
            guard let window else { return }
            Self.windowed.add(self)
            if let topLeft = pendingTopLeft {
                pendingTopLeft = nil
                window.setFrame(Self.frame(size: window.frame.size, topLeft: topLeft), display: true)
            }
        }
    }
    /// Where a window opened for a tab dragged out goes: its top left corner.
    @ObservationIgnored var pendingTopLeft: NSPoint?
    /// Every browser in a window, for the keyboard to find the one in front.
    nonisolated(unsafe) static let windowed = NSHashTable<Browser>.weakObjects()
    /// Every browser there is, private ones included: whatever holds a page.
    nonisolated(unsafe) static let all = NSHashTable<Browser>.weakObjects()
    /// Links waiting for the private window opened for them, by its id.
    static var privateLinks: [UUID: URL] = [:]

    struct ClosedTab {
        var record: TabRecord
        var splitID: UUID?
        var partnerID: UUID?
        var splitIndex: Int?
        /// Where a pinned tab or favorite was, if it was removed.
        var place: PinnedPlace?
        /// The other panes of a split of pinned tabs that unloaded together.
        var companions: [TabRecord] = []
    }

    enum PinnedPlace { case favorite(index: Int), pinned(folder: UUID?, index: Int) }

    @ObservationIgnored private var recentlyClosed: [ClosedTab] = []
    @ObservationIgnored private var clock: Timer?
    @ObservationIgnored private var memoryPressure: DispatchSourceMemoryPressure?
    @ObservationIgnored private var startupTask: Task<Void, Never>?
    @ObservationIgnored private var askingForCapture = false
    @ObservationIgnored private var sleepQueue: [(tabID: UUID, checkDrafts: Bool, capturePicture: Bool)] = []
    @ObservationIgnored private var sleepDrainTask: Task<Void, Never>?
    @ObservationIgnored private var sleepDrainGeneration = 0

    // MARK: - Launch

    static func load() -> Browser {
        let snapshot = readSnapshot()
        return Browser(snapshot: snapshot, library: Library(snapshot: snapshot))
    }

    private static func readSnapshot() -> Snapshot {
        let url = Store.stateURL
        if let data = Store.read(url) {
            if let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) { return snapshot }
            Store.setAside(url)
        }
        if let backup = Store.readBackup(for: url),
           let recovered = try? JSONDecoder().decode(Snapshot.self, from: backup) {
            NSLog("Hop: recovered state from rolling backup")
            return recovered
        }
        let profile = Profile(id: UUID(), name: "Personal")
        let space = SpaceRecord(id: UUID(), name: "Personal", tint: .blue, profileID: profile.id,
                                pinned: [], today: [], selectedTabID: nil)
        return Snapshot(profiles: [profile], spaces: [space], tabs: [], currentSpaceID: space.id,
                        archive: [], settings: AppSettings())
    }

    /// A private window's: site data only in memory, nothing saved.
    let isPrivate: Bool

    /// A private window's browser: one space, a store that lives only in
    /// memory, no history, no session, no site icons on disk. Closing the
    /// window (closeEverything) leaves nothing behind.
    static func makePrivate(settings: AppSettings) -> Browser {
        let profile = Profile(id: UUID(), name: "Private")
        let space = SpaceRecord(id: UUID(), name: "Private", tint: .graphite, profileID: profile.id,
                                pinned: [], today: [], selectedTabID: nil)
        var settings = settings
        settings.searchSuggestions = false
        settings.completeAddresses = false
        let snapshot = Snapshot(profiles: [profile], spaces: [space], tabs: [], currentSpaceID: space.id,
                                archive: [], settings: settings)
        return Browser(snapshot: snapshot, library: Library(snapshot: snapshot, isPrivate: true), isPrivate: true)
    }

    /// Another main window's browser, over the same library: the window
    /// saved at the last quit with this id, or a new one, empty or with a
    /// link, in the space it was opened from.
    static func makeWindow(id: UUID, library: Library) -> Browser? {
        guard let main = library.main, !library.isPrivate else { return nil }
        let saved = library.windowsToRestore.first { $0.id == id }
        library.windowsToRestore.removeAll { $0.id == id }
        let opening = library.opening.removeValue(forKey: id)
        let mine = Dictionary((saved?.spaces ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Every space as the first window has it, with this window's Today and selection.
        let spaces = main.spaces.map { space in
            let own = mine[space.id]
            return SpaceRecord(id: space.id, name: space.name, tint: space.tint, profileID: space.profileID,
                               pinned: space.pinned, today: own?.today ?? [], selectedTabID: own?.selectedTabID,
                               splits: own?.resolvedSplits.isEmpty == false ? own?.resolvedSplits : nil,
                               favorites: space.favorites, recent: own?.recent ?? [], source: space.source)
        }
        // Its own copy of each pinned tab and favorite: where it had got to in
        // this window, or asleep at its pinned page.
        let savedTabs = Dictionary((saved?.tabs ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let sharedIDs = main.spaces.flatMap { $0.favorites + $0.pinned.tabIDs }
        let shared = sharedIDs.compactMap { id -> TabRecord? in
            guard let original = main.tabs[id] else { return nil }
            guard var own = savedTabs[id] else { return original.sharedCopy }
            own.spaceID = original.spaceID
            own.pinnedURL = original.pinnedURL ?? original.url
            return own
        }
        let unpinned = (saved?.tabs ?? []).filter { !Set(sharedIDs).contains($0.id) }
        let snapshot = Snapshot(profiles: library.profiles, spaces: spaces, tabs: shared + unpinned,
                                currentSpaceID: saved?.currentSpaceID ?? opening?.spaceID ?? main.currentSpaceID,
                                archive: [], settings: library.settings)
        let browser = Browser(snapshot: snapshot, library: library, windowID: id)
        if let tab = opening?.tab {
            browser.adoptMoved(tab)
        } else if let url = opening?.url {
            browser.newTab(url)
        }
        browser.pendingTopLeft = opening?.topLeft
        return browser
    }

    /// Every page let go, and with them the in-memory store.
    func closeEverything() {
        closePeek()
        closePageViews()
        sleepDrainTask?.cancel()
        sleepDrainTask = nil
        sleepQueue = []
        for tab in tabs.values {
            tab.wakePicture = nil
            teardown(tab)
        }
        KeptSession.clearAll(in: windowID)
        KeptPlace.clearAll(in: windowID)
        tabs = [:]
        for space in spaces { space.favorites = []; space.pinned = []; space.today = []; space.splits = []; space.recent = []; space.selectedTabID = nil }
        library.forgetEverything()
        recentlyClosed = []
        clock?.invalidate()
        clock = nil
        memoryPressure?.cancel()
        memoryPressure = nil
        startupTask?.cancel()
        startupTask = nil
        library.remove(self)
    }

    /// Its window is closing. A private or another main window's browser
    /// lets go of everything (SwiftUI says so too, as the window's view goes,
    /// but isn't counted on). The first window's pages are kept for when it
    /// opens again, and fall silent.
    func windowWillClose() {
        liveAgentServer?.windowClosed(windowID, keepingTabs: library.main === self)
        // A Little Hop window's question is still there to answer.
        dropMainQuestion()
        if isPrivate {
            closeEverything()
        } else if library.main !== self {
            closeWindow()
        } else {
            for tab in Array(tabs.values) + [peek].compactMap({ $0 }) {
                // It can't ask to download a language now; Little Hop can.
                if tab.translation?.finished == false, tab.liveTranslation == nil { endTranslation(of: tab) }
                if FloatWindow.shared.holds(tab.webView) { FloatWindow.shared.end(pausing: true) }
                tab.webView?.closeAllMediaPresentations {}
                tab.webView?.pauseAllMediaPlayback {}
            }
        }
    }

    /// Another main window closed. Its unpinned tabs go to the archive,
    /// where they can be found again; at quit they stay for next time.
    func closeWindow() {
        guard library.main !== self, !library.terminating else { return }
        liveAgentServer?.windowClosed(windowID)
        closePeek()
        closePageViews()
        sleepDrainTask?.cancel()
        sleepDrainTask = nil
        sleepQueue = []
        for space in spaces {
            for id in space.today { if let tab = tabs[id] { archiveTab(tab, save: false, reselecting: false) } }
        }
        for tab in tabs.values {
            tab.wakePicture = nil
            teardown(tab)
        }
        KeptSession.clearAll(in: windowID)
        KeptPlace.clearAll(in: windowID)
        tabs = [:]
        clock?.invalidate()
        clock = nil
        memoryPressure?.cancel()
        memoryPressure = nil
        startupTask?.cancel()
        startupTask = nil
        library.remove(self)
        library.scheduleSave()
    }

    #if DEBUG
    /// Tears down timers, tasks, and live WebViews so scratch test browsers
    /// release their resources immediately instead of running behind later tests.
    func teardownForTests() {
        startupTask?.cancel()
        startupTask = nil
        clock?.invalidate()
        clock = nil
        memoryPressure?.cancel()
        memoryPressure = nil
        sleepDrainTask?.cancel()
        sleepDrainTask = nil
        sleepQueue = []
        answerQuestion(.unanswered)
        closePeek()
        for tab in Array(littleTabs.values) {
            teardown(tab)
        }
        littleTabs = [:]
        closePageViews()
        for tab in tabs.values {
            tab.wakePicture = nil
            teardown(tab)
        }
        KeptSession.clearAll(in: windowID)
        KeptPlace.clearAll(in: windowID)
        tabs = [:]
    }
    #endif

    private init(snapshot: Snapshot, library: Library, isPrivate: Bool = false, windowID: UUID = UUID()) {
        self.isPrivate = isPrivate
        self.library = library
        self.windowID = windowID
        // A damaged or hand-edited file is made consistent before anything
        // relies on it: every id once, every tab in exactly one list, of its
        // own space.
        let profiles = library.profiles
        let profileIDs = Set(profiles.map(\.id))

        var seenSpaces = Set<UUID>()
        var spaces = snapshot.spaces.filter { seenSpaces.insert($0.id).inserted }.map(Space.init(record:))
        if spaces.isEmpty { spaces = [Space(name: "Personal", tint: .blue, profileID: profiles[0].id)] }
        for space in spaces where !profileIDs.contains(space.profileID) {
            space.profileID = profiles[0].id
        }

        let spaceIDs = Set(spaces.map(\.id))
        var tabs: [UUID: BrowserTab] = [:]
        // Favorites as older versions kept them, per profile. One whose last
        // space is gone is kept; it's given one of its profile's below.
        let legacyFavorites = snapshot.favorites ?? [:]
        let legacyIDs = Set(legacyFavorites.values.flatMap { $0 })
        for record in snapshot.tabs where (spaceIDs.contains(record.spaceID) || legacyIDs.contains(record.id)) && tabs[record.id] == nil {
            tabs[record.id] = BrowserTab(record: record)
        }
        var claimed = Set<UUID>()
        for space in spaces {
            space.favorites = space.favorites.filter { id in tabs[id]?.spaceID == space.id && claimed.insert(id).inserted }
            space.pinned = space.pinned.pruned { id in tabs[id]?.spaceID == space.id && claimed.insert(id).inserted }
            space.today = space.today.filter { id in tabs[id]?.spaceID == space.id && claimed.insert(id).inserted }
        }
        // A profile's row stays together: in the space you were in, if it's
        // one of the profile's, or else in its first space, or else in a
        // space made for it (its last space was deleted or moved away).
        for (key, ids) in legacyFavorites.sorted(by: { $0.key < $1.key }) {
            guard let profileID = UUID(uuidString: key), profileIDs.contains(profileID),
                  ids.contains(where: { tabs[$0] != nil && !claimed.contains($0) }) else { continue }
            let home = spaces.first(where: { $0.id == snapshot.currentSpaceID && $0.profileID == profileID })
                ?? spaces.first(where: { $0.profileID == profileID })
                ?? {
                    let made = Space(name: profiles.first { $0.id == profileID }?.name ?? "Favorites", tint: .graphite, profileID: profileID)
                    spaces.append(made)
                    return made
                }()
            for id in ids {
                guard let tab = tabs[id], !claimed.contains(id) else { continue }
                claimed.insert(id)
                tab.spaceID = home.id
                home.favorites.append(id)
            }
        }
        let records = Dictionary(snapshot.spaces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for space in spaces {
            // A favorite always has a page to go back to.
            for id in space.favorites where tabs[id]?.pinnedURL == nil { tabs[id]?.pinnedURL = tabs[id]?.url }
            let mine = Set(space.allTabIDs)
            if let selected = space.selectedTabID, !mine.contains(selected) { space.selectedTabID = nil }
            if records[space.id]?.recent == nil {
                // Older files didn't keep it: the tabs you'd evidently been on,
                // latest first.
                let opened = space.allTabIDs.compactMap { tabs[$0] }
                    .filter { space.today.contains($0.id) || $0.interactionState != nil }
                    .sorted { $0.lastActive > $1.lastActive }.map(\.id)
                space.recent = ([space.selectedTabID].compactMap { $0 } + opened.filter { $0 != space.selectedTabID })
            } else {
                var seen = Set<UUID>()
                space.recent = space.recent.filter { mine.contains($0) && seen.insert($0).inserted }
            }
        }
        tabs = tabs.filter { claimed.contains($0.key) }

        self.spaces = spaces
        self.tabs = tabs
        self.currentSpaceID = spaceIDs.contains(snapshot.currentSpaceID) ? snapshot.currentSpaceID : spaces[0].id
        for space in spaces {
            space.owner = self
            validateSplits(in: space)
        }
        library.add(self)
        Browser.all.add(self)
        PageLife.start()
        start()
        #if DEBUG
        if isPrivate { Browser.debugPrivate = self } else if library.main === self { Browser.debugShared = self }
        #endif
    }

    #if DEBUG
    /// For the debug tools only.
    static weak var debugShared: Browser?
    static weak var debugPrivate: Browser?
    #endif

    private func start() {
        Blocker.shared.compile()
        ReservedShortcuts.install()
        QuitGuard.install()
        // ⌃Tab goes to the browser of the window in front.
        SwitcherKeys.install()
        FullScreenReturn.start()
        if let tab = selectedTab {
            wake(tab)
            if let split = split(of: tab) { split.tabIDs.compactMap { tabs[$0] }.forEach(wake) }
        }
        clock = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        clock?.tolerance = 10
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let event = self.memoryPressure?.data else { return }
                let critical = event.contains(.critical)
                self.runHousekeeping(now: .now, sleepOverride: critical ? 0 : 5 * 60,
                                     bypassMediaGrace: critical, lowMemory: true)
            }
        }
        pressure.resume()
        memoryPressure = pressure
        startupTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            // The command bar's search index, built before you first type,
            // and icons for pins no page has shown yet.
            if let self {
                self.history(for: self.currentSpace.profileID).warm()
                if !Store.isScratch { self.prefetchIcons() }
            }
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.tick()
        }
        if !isPrivate, library.main === self { removePendingProfileData() }
    }

    // MARK: - Lookups

    /// Every page with a tab: the window's tabs, a peek, Little Hop windows'.
    var allPages: [BrowserTab] { Array(tabs.values) + [peek].compactMap { $0 } + Array(littleTabs.values) }

    /// Every tab currently shown in the main window, a peek, or an open Little Hop window.
    var visiblePageIDs: Set<UUID> {
        var ids = shownTabs(in: currentSpace)
        if let peekID = peek?.id { ids.insert(peekID) }
        ids.formUnion(littleTabs.keys)
        return ids
    }

    /// Every main window's pages: a site's choices apply in all of them.
    var everyWindowsPages: [BrowserTab] { library.browsers.flatMap(\.allPages) }

    var currentSpace: Space { space(currentSpaceID) ?? spaces[0] }
    var selectedTab: BrowserTab? { currentSpace.selectedTabID.flatMap { tabs[$0] } }

    func space(_ id: UUID) -> Space? { spaces.first { $0.id == id } }

    func dataStore(for profileID: UUID) -> WKWebsiteDataStore { library.dataStore(for: profileID) }

    func history(for profileID: UUID) -> HistoryStore { library.history(for: profileID) }

    // MARK: - Waking and sleeping

    /// Gives a tab its web view, restoring where it was. When a GUI window is
    /// already present, defers `interactionState` / initial load until the view
    /// enters the window and lays out (with a short fallback for background tabs),
    /// and waits briefly for any restored profile session cookies.
    func wake(_ tab: BrowserTab) {
        guard tab.webView == nil, let space = space(tab.spaceID) else { return }
        let store = dataStore(for: space.profileID)
        let webView = WebFactory.makeWebView(dataStore: store, browser: self)
        attach(webView, to: tab)
        liveAgentServer?.tabWoke(tab, in: self)

        let wakeScripts = [KeptSession.restoreScript(for: tab.id, in: windowID),
                           KeptPlace.restoreScript(for: tab.id, in: windowID)].compactMap { $0 }
        if !wakeScripts.isEmpty {
            Blocker.shared.setWakeScripts(wakeScripts, on: webView.configuration.userContentController)
        }

        if tab.wakePicture != nil {
            tab.wakeCoverTask?.cancel()
            tab.wakeCoverTask = Task { [weak tab] in
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled else { return }
                tab?.wakePicture = nil
                tab?.wakeCoverTask = nil
            }
        }

        tab.wakeLoadGeneration += 1
        let loadGen = tab.wakeLoadGeneration
        let state = tab.pendingWakeState ?? tab.interactionState
        tab.pendingWakeState = state
        let url = tab.url ?? tab.pinnedURL
        // Only ever for the tab's first load (see BrowserTab.referer).
        let referer = tab.referer
        tab.referer = nil
        let beginLoad: @MainActor () -> Void = { [weak tab, weak webView] in
            guard let tab, let webView, tab.webView === webView, tab.wakeLoadGeneration == loadGen else { return }
            let pending = tab.pendingWakeState
            tab.pendingWakeState = nil
            if let pending {
                tab.interactionState = nil
                webView.interactionState = pending
                tab.interactionStateDirty = true
            } else if let url {
                WebFactory.load(url, in: webView, referer: referer)
            }
        }
        let loadAfterReady: @MainActor () -> Void = {
            SessionCookies.beforeLoad(in: store) {
                Blocker.shared.whenReady(timeout: 0.25, beginLoad)
            }
        }
        if window != nil, let pageView = webView as? PageView {
            pageView.whenInWindow(fallback: 0.35, loadAfterReady)
        } else {
            loadAfterReady()
        }
    }

    /// Probes an already-awake tab when re-selected to recover from a background
    /// WebContent process that terminated silently without firing WebKit's delegate.
    func revive(_ tab: BrowserTab) {
        guard let webView = tab.webView, !tab.isLoading, tab.url != nil else { return }
        webView.evaluateJavaScript("document.readyState", in: nil, in: .defaultClient) { [weak tab, weak webView] result in
            MainActor.assumeIsolated {
                // On macOS 27 a dead page's answer is an unsupported result,
                // which text never is.
                guard case .failure(let error) = result,
                      [.webContentProcessTerminated, .javaScriptResultTypeIsUnsupported].contains((error as? WKError)?.code),
                      let tab, let webView, tab.webView === webView else { return }
                // WebKit drops a load it's asked for while it answers. By then
                // it may have said the page died, which loads it again too.
                DispatchQueue.main.async { [weak tab, weak webView] in
                    guard let tab, let webView, tab.webView === webView, !webView.isLoading else { return }
                    Self.reload(webView, of: tab)
                }
            }
        }
    }

    func attach(_ webView: WKWebView, to tab: BrowserTab) {
        tab.controller = TabController(tab: tab, browser: self, webView: webView)
        if let page = webView as? PageView {
            page.isPrivate = isPrivate
            page.onInput = { [weak tab] in tab?.downloads.input() }
            page.onOpen = { [weak tab] in
                tab?.downloads.opened($0)
                tab?.controller?.opened($0)
            }
        }
        tab.webView = webView
        tab.controller?.syncAudio()
        if tab.isMuted { PageMuter.set(true, on: webView) }
        MediaCoordinator.shared.settleKeepAwake(for: tab)
    }

    /// Lets go of a tab's web view; it keeps its address and history.
    func sleep(_ tab: BrowserTab, keepingState: Bool = true) {
        // Forgetting applies to a tab that's already asleep too.
        if !keepingState {
            tab.pendingWakeState = nil
            tab.interactionState = nil
            tab.wakePicture = nil
            KeptSession.clear(for: tab.id, in: windowID)
            KeptPlace.clear(for: tab.id, in: windowID)
        }
        guard let webView = tab.webView else { return }
        if keepingState {
            if let pending = tab.pendingWakeState {
                tab.interactionState = pending
                tab.pendingWakeState = nil
            } else if webView.url != nil || tab.interactionState == nil {
                tab.interactionState = webView.interactionState as? Data
            }
        }
        teardown(tab)
    }

    /// Captures a disk-backed wake snapshot cover (unless under memory pressure),
    /// `sessionStorage` (≤512 KB, never private), and inner-scroller position before
    /// putting `tab` to sleep, re-checking that the tab wasn't selected or given a
    /// draft in flight. Housekeeping sleeps run serially so idle bursts never allocate
    /// multiple Retina snapshots at once; explicit user sleep (`byHand: true`) runs
    /// immediately and allows sleeping background audio tabs too.
    func sleepGracefully(_ tab: BrowserTab, checkDrafts: Bool = false, capturePicture: Bool = true, byHand: Bool = false) {
        guard let webView = tab.webView, !shownTabs(in: currentSpace).contains(tab.id),
              webView.fullscreenState == .notInFullscreen else { return }
        if !byHand {
            guard !tab.keepsPage, !downloads.isDownloading(in: webView) else { return }
            if !sleepQueue.contains(where: { $0.tabID == tab.id }) {
                sleepQueue.append((tab.id, checkDrafts, capturePicture))
            }
            drainSleepQueue()
            return
        }
        Task { [weak self, weak tab] in
            guard let self, let tab else { return }
            await self.performGracefulSleep(tab, checkDrafts: checkDrafts, capturePicture: capturePicture, byHand: true)
        }
    }

    private func drainSleepQueue() {
        guard sleepDrainTask == nil else { return }
        sleepDrainGeneration += 1
        let gen = sleepDrainGeneration
        sleepDrainTask = Task { [weak self] in
            defer {
                if self?.sleepDrainGeneration == gen { self?.sleepDrainTask = nil }
            }
            while let self, !Task.isCancelled, !self.sleepQueue.isEmpty {
                let next = self.sleepQueue.removeFirst()
                guard let tab = self.tabs[next.tabID] else { continue }
                await self.performGracefulSleep(tab, checkDrafts: next.checkDrafts,
                                                capturePicture: next.capturePicture, byHand: false)
            }
        }
    }

    private func performGracefulSleep(_ tab: BrowserTab, checkDrafts: Bool, capturePicture: Bool, byHand: Bool) async {
        guard tabs[tab.id] === tab, let webView = tab.webView, !shownTabs(in: currentSpace).contains(tab.id),
              webView.fullscreenState == .notInFullscreen else { return }
        if !byHand, tab.keepsPage || isAgentControlled(tab) || downloads.isDownloading(in: webView) { return }
        let expectedURL = tab.url
        if checkDrafts, let space = space(tab.spaceID), await splitHasDraft(tab, in: space) { return }
        let picture = capturePicture ? await KeptPicture.capture(from: webView, inMemory: isPrivate) : nil
        let storage = await KeptSession.capture(from: webView, isPrivate: isPrivate)
        let place = await KeptPlace.capture(from: webView)
        guard tabs[tab.id] === tab, tab.webView === webView, tab.url == expectedURL,
              !shownTabs(in: currentSpace).contains(tab.id),
              webView.fullscreenState == .notInFullscreen else { return }
        if !byHand, tab.keepsPage || downloads.isDownloading(in: webView) { return }
        if checkDrafts, let space = space(tab.spaceID), await splitHasDraft(tab, in: space) { return }
        let openIDs = Set(tabs.keys)
        KeptSession.remember(storage, for: tab.id, in: windowID, keeping: openIDs)
        KeptPlace.remember(place, for: tab.id, in: windowID, keeping: openIDs)
        tab.wakePicture = picture
        sleep(tab, keepingState: true)
    }

    func teardown(_ tab: BrowserTab) {
        dropQuestion(for: tab)
        forgetClosing(tab)
        endDialog(of: tab)
        dropFillOffer(for: tab)
        tab.controller?.detach()
        tab.controller = nil
        if let webView = tab.webView {
            // A floating video goes with its page.
            if FloatWindow.shared.holds(webView) { FloatWindow.shared.end() }
            (webView as? PageView)?.pdfViewer = nil
            (webView as? PageView)?.jsonViewer = nil
            NotificationCenter.default.post(name: WebHost.pageClosed, object: webView)
        }
        if let webView = tab.webView, let window = webView.window, let responder = window.firstResponder as? NSView,
           responder === webView || responder.isDescendant(of: webView) {
            window.makeFirstResponder(nil)
        }
        MediaCoordinator.shared.teardown(tab)
        tab.webView?.removeFromSuperview()
        // Closed now, not whenever the last hold on its view goes (see PageLife).
        tab.webView?.closePage()
        tab.webView = nil
        PageLife.sweepSoon()
        tab.pdfViewer = nil
        tab.pdfLoadGeneration += 1
        cancelLargeJSON(in: tab)
        tab.jsonViewer = nil
        tab.keptJSON = nil
        tab.jsonLoadGeneration += 1
        tab.wakeLoadGeneration += 1
        tab.pendingWakeState = nil
        tab.wakeCoverTask?.cancel()
        tab.wakeCoverTask = nil
        tab.showingDialog = false
        tab.askingToLeave = false
        tab.ignoringClose = nil
        tab.isLoading = false
        tab.progress = 0
        tab.usingCamera = false
        tab.usingMicrophone = false
        tab.isFullscreen = false
        tab.readerAvailable = false
        endTranslation(of: tab)
        tab.floatGeneration += 1
        tab.floatPending = false
        tab.videoFloating = false
        closePageViews(of: tab)
    }

    // MARK: - Opening and selecting

    func select(_ tab: BrowserTab) {
        if tab === selectedTab, tab.spaceID == currentSpaceID, peek == nil, FullScreenReturn.front(tab) {
            return
        }
        if peek !== tab { closePeek() }
        // A peek or a Little Hop window becoming a tab brings its card along.
        if passwordTabID != tab.id { dropMainPasswordOffer() }
        let previous = selectedTab
        let before = shownTabs(in: currentSpace)
        let focusedBefore = previous?.id
        if tab.spaceID != currentSpaceID { currentSpaceID = tab.spaceID }
        guard let space = space(tab.spaceID) else { return }
        // A tab's clock starts when you leave it, not when you arrived. Stamp
        // every visible split pane leaving or arriving so unfocused panes don't
        // sleep or archive ahead of the pane you were working in.
        let now = Date.now
        previous?.lastActive = now
        previous?.interactionStateDirty = true
        let wasAwake = tab.isAwake
        wake(tab)
        if wasAwake { revive(tab) }
        tab.lastActive = now
        space.selectedTabID = tab.id
        space.visited(tab.id)
        // Wake all companions if it's in a split.
        if let split = split(of: tab) { split.tabIDs.compactMap { tabs[$0] }.forEach(wake) }
        let after = shownTabs(in: space)
        if let question = pageQuestion, !after.contains(question.tabID) { dropMainQuestion() }
        for id in before.subtracting(after) { tabs[id]?.lastActive = now }
        for id in after { tabs[id]?.lastActive = now }
        closePageViews(keeping: visiblePageIDs)
        if previous !== tab {
            screenChanged(from: before, to: after, focusedLeaving: focusedBefore)
            closeMainFind()
            GlassPanes.unsettle(window)
        }
        flushPendingTranslations(for: after)
        scheduleSave()
    }

    /// Puts a tab that's opening at the end of Today: the ones above keep
    /// their places, and with them their ⌘1–⌘8.
    func appendToToday(_ tab: BrowserTab, in space: Space) {
        space.today.append(tab.id)
        arrivingTabID = tab.id
    }

    /// A new tab, at the end of Today unless given a place.
    @discardableResult
    func newTab(_ url: URL?, in space: Space? = nil, select shouldSelect: Bool = true, at index: Int? = nil,
                referer: String? = nil) -> BrowserTab {
        let space = space ?? currentSpace
        let tab = BrowserTab(spaceID: space.id, url: url)
        tab.referer = referer
        tabs[tab.id] = tab
        if let index {
            space.today.insert(tab.id, at: min(max(index, 0), space.today.count))
        } else {
            appendToToday(tab, in: space)
        }
        if shouldSelect { select(tab) } else { wake(tab) }
        scheduleSave()
        return tab
    }

    /// Duplicates `tab` right beside it (or at the end of Today if pinned/favorite),
    /// copying its back/forward `interactionState` so history and scroll carry over.
    @discardableResult
    func duplicate(_ tab: BrowserTab) -> BrowserTab? {
        guard let space = space(tab.spaceID), let url = tab.url ?? tab.pinnedURL else { return nil }
        let copy = BrowserTab(spaceID: space.id, url: url)
        copy.openedFrom = tab.id
        copy.title = tab.title
        copy.favicon = tab.favicon
        copy.interactionState = tab.pendingWakeState
            ?? (tab.webView?.url != nil ? tab.webView?.interactionState as? Data : nil)
            ?? tab.interactionState
        tabs[copy.id] = copy
        if let idx = space.today.firstIndex(of: tab.id) {
            space.today.insert(copy.id, at: idx + 1)
        } else {
            appendToToday(copy, in: space)
        }
        select(copy)
        scheduleSave()
        return copy
    }

    func load(_ url: URL, in tab: BrowserTab) {
        closePageViews(of: tab)
        // Whatever it was opened for, it's for this now.
        tab.followsLink = false
        tab.url = url
        tab.wakeLoadGeneration += 1
        tab.pendingWakeState = nil
        tab.interactionState = nil
        if let webView = tab.webView {
            // (Whatever an agent does with it meanwhile, but not after another of yours.)
            let load = UUID()
            tab.sentElsewhere = load
            whereItCanAsk(tab) {
                if tab.webView === webView, tab.sentElsewhere == load { WebFactory.load(url, in: webView) }
            }
        } else {
            wake(tab)
        }
        scheduleSave()
    }

    /// You're sending a tab elsewhere, perhaps from out of sight (Back to
    /// Pinned Page). A page an agent has used stays if it can't ask you (see
    /// askBeforeLeaving), so that one comes to the front first.
    private func whereItCanAsk(_ tab: BrowserTab, _ go: @escaping () -> Void) {
        guard tab.usedByAgent, let webView = tab.webView, TabController.windowToAsk(over: webView) == nil else { return go() }
        if FloatWindow.shared.holds(webView) { FloatWindow.shared.end() }
        if tabs[tab.id] === tab { select(tab) }
        Task {
            let deadline = ContinuousClock.now + .milliseconds(500)
            while TabController.windowToAsk(over: webView) == nil, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
            go()
        }
    }

    func open(_ url: URL, mode: CommandBarMode) {
        commandBar = nil
        switch mode {
        case .editCurrent:
            // ⌘L changes the page in front: the peek's, while one is open.
            if let tab = pageTab { load(url, in: tab) } else { newTab(url) }
        case .newTab:
            let origin = selectedTab?.id
            newTab(url).openedFrom = origin
        case .split(let replacing):
            let placement: SplitPlacement = replacing.map { .replace($0) } ?? .trailing
            openNewTabInSplit(url, placement: placement)
        }
    }

    func showCommandBar(_ mode: CommandBarMode) {
        let mode: CommandBarMode = switch mode {
        case .editCurrent where pageTab == nil: .newTab
        case .split where selectedTab == nil: .newTab
        default: mode
        }
        guard commandBar != mode else { return }
        // Only hold keys when our window (or a Little Hop window) is key, or no
        // fullscreen window currently holds keyboard focus.
        let key = NSApp.keyWindow
        if key == nil || key === window || activeLittleID != nil || FullScreenControl.owning(window: key)?.fullscreenPage == nil {
            KeyBuffer.hold(for: "commandbar")
        }
        commandBar = mode
    }

    /// A link from another app.
    func openExternal(_ url: URL) { newTab(url) }

    /// ⌘-click or the middle button: a new tab in the link's space, which
    /// loads behind the page; with ⇧, in front. `referer` is what the
    /// click would have sent.
    func openInNewTab(_ url: URL, from opener: BrowserTab, background: Bool, referer: String? = nil, picked: Bool = false) {
        guard let space = space(opener.spaceID) else { return }
        let origin = origin(of: opener, in: space)
        let tab = newTab(url, in: space, select: !background, referer: referer)
        tab.openedFrom = origin
        tab.follow(from: opener, picked: picked)
        if background { space.openedBehind(tab.id) }
    }

    /// Where a tab opened from `opener` goes back to. A peek or Little Hop
    /// isn't in the sidebar: the space's own tab in front stands in for it.
    private func origin(of opener: BrowserTab, in space: Space) -> UUID? {
        tabs[opener.id] == nil ? space.selectedTabID : opener.id
    }

    /// A link in a new private window of its own.
    func openPrivateWindow(_ url: URL) {
        guard let openWindow else { return }
        let id = UUID()
        Browser.privateLinks[id] = url
        openWindow(id: "private", value: id)
    }

    /// A popup the page opened becomes a tab, keeping its link to its opener
    /// (sign-in windows need it).
    @discardableResult
    func adopt(_ webView: WKWebView, openedBy opener: BrowserTab, url: URL?, background: Bool, picked: Bool = false) -> BrowserTab {
        let space = space(opener.spaceID) ?? currentSpace
        let tab = BrowserTab(spaceID: space.id, url: url)
        tab.openedFrom = origin(of: opener, in: space)
        tab.follow(from: opener, picked: picked)
        tabs[tab.id] = tab
        appendToToday(tab, in: space)
        attach(webView, to: tab)
        if background { space.openedBehind(tab.id) } else { select(tab) }
        scheduleSave()
        return tab
    }

    func selectAdjacent(_ step: Int) {
        let order = sidebarOrder(in: currentSpace)
        guard !order.isEmpty else { return }
        let visibleIDs = shownTabs(in: currentSpace)
        guard let index = order.firstIndex(where: { visibleIDs.contains($0.id) }) else {
            select(step > 0 ? order[0] : order[order.count - 1])
            return
        }
        select(order[((index + step) % order.count + order.count) % order.count])
    }

    /// ⌘1–⌘8 pick that sidebar stop; ⌘9 the last. A split counts as one stop.
    func selectTab(number n: Int) {
        let order = sidebarOrder(in: currentSpace)
        guard !order.isEmpty else { return }
        if n == 9 { select(order[order.count - 1]) } else if n <= order.count { select(order[n - 1]) }
    }

    // MARK: - Closing

    /// Tabs whose pages have something to ask before they close, one after
    /// another (see TabController.askBeforeLeaving).
    @ObservationIgnored var asksToLeave: [UUID] = []

    func close(_ tab: BrowserTab, animated: Bool) {
        if animated { withAnimation(Motion.slide(0.22)) { close(tab) } } else { close(tab) }
    }

    func close(_ tab: BrowserTab) { close(tab, remembering: true) }

    /// `remembering: false` leaves it out of what ⇧⌘T reopens: a tab that
    /// only ever started a download would start it again.
    func close(_ tab: BrowserTab, remembering: Bool) {
        if tab === peek { return closePeek() }
        if let little = littleTabs.first(where: { $0.value === tab })?.key { return closeLittle(little) }
        // Closed already, or in another window by now.
        guard tabs[tab.id] === tab, let space = space(tab.spaceID) else { return }
        let before = shownTabs(in: currentSpace)
        let focusedBefore = selectedTab?.id
        let wasSelected = space.selectedTabID == tab.id
        let existingSplit = split(containing: tab.id, in: space)
        let splitSlot = existingSplit?.tabIDs.firstIndex(of: tab.id)
        // Closed is closed: it's no longer a tab to go back to.
        space.recent.removeAll { $0 == tab.id }
        // It leaves its split (a pinned tab too, or its companion would
        // wake it straight back up); the neighbor shows on its own.
        let otherHalf = leaveSplit(tab)
        let next = wasSelected && otherHalf == nil ? nextTab(closing: tab, in: space) : nil
        if tab.isPinned {
            // As in Arc, a pinned tab or favorite stays: closing it unloads
            // it and sends it back to its pinned page. ⇧⌘T goes back to
            // where it had got to.
            if remembering, tab.hasLeftPinnedHome {
                remember(ClosedTab(record: tab.record, splitID: existingSplit?.id,
                                   partnerID: otherHalf?.id, splitIndex: splitSlot))
            }
            sleep(tab, keepingState: false)
            tab.url = tab.pinnedURL
            // Opened again from the sidebar, it has nowhere to go back to.
            tab.openedFrom = nil
        } else {
            if remembering {
                remember(ClosedTab(record: tab.record, splitID: existingSplit?.id,
                                   partnerID: otherHalf?.id, splitIndex: splitSlot))
            }
            space.today.removeAll { $0 == tab.id }
            tab.wakePicture = nil
            KeptSession.clear(for: tab.id, in: windowID)
            KeptPlace.clear(for: tab.id, in: windowID)
            teardown(tab)
            tabs[tab.id] = nil
            liveAgentServer?.tabClosed(tab.id, in: windowID)
        }
        if wasSelected { reselect(otherHalf ?? next ?? previousTab(in: space), in: space) }
        let after = shownTabs(in: currentSpace)
        let now = Date.now
        for id in before.subtracting(after) { tabs[id]?.lastActive = now }
        if before != after { GlassPanes.unsettle(window) }
        screenChanged(from: before, to: after, focusedLeaving: focusedBefore)
        scheduleSave()
    }

    /// A tab dragged out of the window: a new window with it, its top left
    /// corner where it was let go (`point`, on screen). One of Today's moves
    /// there, page and all; a favorite or pinned tab stays put and the new
    /// window opens its page.
    func moveToNewWindow(_ tab: BrowserTab, at point: NSPoint) {
        guard let openWindow, !isPrivate, tabs[tab.id] === tab, let space = space(tab.spaceID) else { return }
        let id = UUID()
        if tab.isPinned {
            guard let url = tab.url ?? tab.pinnedURL else { return }
            library.opening[id] = Library.Opening(spaceID: space.id, url: url, topLeft: point)
        } else {
            let before = shownTabs(in: currentSpace)
            let focusedBefore = selectedTab?.id
            let wasSelected = space.selectedTabID == tab.id
            space.recent.removeAll { $0 == tab.id }
            let otherHalf = leaveSplit(tab)
            space.today.removeAll { $0 == tab.id }
            dropQuestion(for: tab)
            // Still waiting to be translated: this window can't ask for it now.
            if tab.translation?.finished == false, tab.liveTranslation == nil { endTranslation(of: tab) }
            dropFillOffer(for: tab)
            // The page leaves this window without closing: the new one takes it.
            callOffClose(of: tab)
            endDialog(of: tab)
            tab.controller?.detach()
            tab.controller = nil
            // A floating video comes back first: the page moves with its tab.
            if FloatWindow.shared.holds(tab.webView) { FloatWindow.shared.end() }
            if let webView = tab.webView {
                if let window = webView.window, let responder = window.firstResponder as? NSView,
                   responder === webView || responder.isDescendant(of: webView) {
                    window.makeFirstResponder(nil)
                }
                webView.removeFromSuperview()
            }
            tabs[tab.id] = nil
            KeptSession.move(tab.id, from: windowID, to: id)
            KeptPlace.move(tab.id, from: windowID, to: id)
            liveAgentServer?.tabMoved(tab.id, from: windowID, to: id)
            // Nothing of this window's goes with it: its reader or source, a float being decided.
            closePageViews(of: tab)
            tab.floatGeneration += 1
            tab.floatPending = false
            library.opening[id] = Library.Opening(spaceID: space.id, tab: tab, topLeft: point)
            if wasSelected { reselect(otherHalf ?? previousTab(in: space), in: space) }
            let after = shownTabs(in: currentSpace)
            let now = Date.now
            for other in before.subtracting(after) { tabs[other]?.lastActive = now }
            screenChanged(from: before, to: after, focusedLeaving: focusedBefore)
            scheduleSave()
        }
        openWindow(id: "window", value: id)
    }

    /// A tab dragged here out of another window, at the top of Today.
    func adoptMoved(_ tab: BrowserTab) {
        let space = space(tab.spaceID) ?? currentSpace
        tab.spaceID = space.id
        // Where it was opened from is in the window it left.
        tab.openedFrom = nil
        tabs[tab.id] = tab
        space.today.insert(tab.id, at: 0)
        if let webView = tab.webView {
            attach(webView, to: tab)
            // What the page did on its way between windows, which its new
            // controller hears only as it changes.
            tab.isLoading = webView.isLoading
            tab.progress = webView.estimatedProgress
            tab.canGoBack = webView.canGoBack
            tab.canGoForward = webView.canGoForward
            if let title = webView.title, !title.isEmpty { tab.title = title }
            tab.controller?.settleAddress()
        }
        select(tab)
        scheduleSave()
    }

    /// A window's frame with its top left corner at `topLeft`, kept on the
    /// screen it's dropped on (all of it, as far as it fits).
    static func frame(size: NSSize, topLeft: NSPoint) -> NSRect {
        var frame = NSRect(x: topLeft.x, y: topLeft.y - size.height, width: size.width, height: size.height)
        guard let area = (NSScreen.screens.first { $0.frame.contains(topLeft) } ?? NSScreen.main)?.visibleFrame else { return frame }
        frame.size.width = min(frame.width, area.width)
        frame.size.height = min(frame.height, area.height)
        frame.origin.x = min(max(frame.minX, area.minX), area.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, area.minY), area.maxY - frame.height)
        return frame
    }

    /// The tab a space shows next. A space that isn't on screen only
    /// remembers it: a popup closing in the background doesn't pull you there.
    func reselect(_ tab: BrowserTab?, in space: Space) {
        if space.id == currentSpaceID, let tab {
            select(tab)
        } else {
            space.selectedTabID = tab?.id
        }
    }

    /// The tab to show when the one in front closes, as in Safari: the one it
    /// was opened from, else one you just opened from it, else the next one
    /// down the sidebar, else the one above. Only tabs you've opened count,
    /// as in `previousTab`. Ask before `tab` leaves its lists: its place in
    /// the sidebar decides.
    func nextTab(closing tab: BrowserTab, in space: Space) -> BrowserTab? {
        let leaving = split(containing: tab.id, in: space)?.tabIDs ?? [tab.id]
        let opened = Set(space.recent).intersection(space.allTabIDs).subtracting(leaving)
        if let origin = tab.openedFrom, opened.contains(origin) { return tabs[origin] }
        // Safari puts these beside the page; here they're at the end of Today.
        if let last = space.recent.first(where: opened.contains),
           let origin = tabs[last]?.openedFrom, leaving.contains(origin) { return tabs[last] }
        let stops = sidebarStops(in: space)
        let above, below: Int
        if let index = stops.firstIndex(where: { leaving.contains($0.tab.id) }) {
            (above, below) = (index, index + 1)
        } else {
            // In a closed folder: where it would be with the folder open.
            let places = space.favorites + space.pinned.tabIDs + space.today
            guard let place = places.firstIndex(where: leaving.contains) else { return nil }
            let after = Set(places[place...])
            above = stops.firstIndex { after.contains($0.place) } ?? stops.count
            below = above
        }
        return (stops[below...].first { opened.contains($0.tab.id) } ?? stops[..<above].last { opened.contains($0.tab.id) })?.tab
    }

    /// The last tab you were on, for when the one in front goes some other
    /// way than closing (it moved, or another window removed it), or nothing
    /// near it will do. Never a tab you haven't opened, or a pinned tab
    /// you've closed since: with none left, the space shows nothing rather
    /// than loading an old bookmark.
    func previousTab(in space: Space) -> BrowserTab? {
        let mine = Set(space.allTabIDs)
        return space.recent.lazy.filter { $0 != space.selectedTabID && mine.contains($0) }.compactMap { self.tabs[$0] }.first
    }

    /// Closes the specific tab whose page was in HTML5 fullscreen (whether a
    /// regular tab, a peek, or a Little Hop window) rather than assuming the
    /// main window's selected tab.
    func closeFullscreenTab(_ tab: BrowserTab) {
        if littleTabs[tab.id] === tab || peek === tab || tabs[tab.id] === tab { askToClose(tab) }
    }

    func closeSelected() {
        if commandBar != nil { commandBar = nil; return }
        // The Little Hop window in front comes first; a peek in the main window waits.
        if let little = activeLittleID {
            if let tab = littleTabs[little] { askToClose(tab) }
            return
        }
        if let peek { return askToClose(peek) }
        if let visible = visibleSplit, let record = split(id: visible.id, in: currentSpace),
           isAllPinned(record, in: currentSpace) {
            return askToUnload(record, in: currentSpace)
        }
        if let tab = selectedTab { return askToClose(tab) }
        // An empty private or other window closes, as an empty window does
        // elsewhere. The first window stays: Little Hop and links from other
        // apps go there.
        if isPrivate || !isFirstWindow, let window = window ?? NSApp.keyWindow, window.isKeyWindow { window.performClose(nil) }
    }

    /// Removes a pinned tab or favorite, in every window. ⇧⌘T puts it back.
    func remove(_ tab: BrowserTab) {
        guard let space = space(tab.spaceID) else { return }
        let wasSelected = space.selectedTabID == tab.id
        let existingSplit = split(containing: tab.id, in: space)
        let place = space.favorites.firstIndex(of: tab.id).map { PinnedPlace.favorite(index: $0) }
            ?? space.pinned.location(of: tab.id).map { .pinned(folder: $0.parent, index: $0.index) }
        let otherHalf = leaveSplit(tab)
        remember(ClosedTab(record: tab.record, splitID: existingSplit?.id, partnerID: otherHalf?.id,
                           splitIndex: existingSplit?.tabIDs.firstIndex(of: tab.id), place: place))
        let next = wasSelected && otherHalf == nil ? nextTab(closing: tab, in: space) : nil
        space.forget(tab.id)
        tab.wakePicture = nil
        KeptSession.clear(for: tab.id, in: windowID)
        KeptPlace.clear(for: tab.id, in: windowID)
        teardown(tab)
        tabs[tab.id] = nil
        liveAgentServer?.tabClosed(tab.id, in: windowID)
        if wasSelected { reselect(otherHalf ?? next ?? previousTab(in: space), in: space) }
        GlassPanes.unsettle(window)
        scheduleSave()
    }

    /// Adds to what ⇧⌘T reopens.
    func remember(_ closed: ClosedTab) {
        recentlyClosed.append(closed)
        // Room for what Close Other Tabs closes at once.
        if recentlyClosed.count > 100 { recentlyClosed.removeFirst() }
    }

    /// Sends a pinned tab back to where it was when it closed. Not one that's
    /// been opened since: that would lose what's in it now.
    private func putBack(_ record: TabRecord) -> BrowserTab? {
        guard let pin = tabs[record.id], pin.isPinned, !pin.isAwake, pin.interactionState == nil else { return nil }
        pin.url = record.url
        pin.title = record.title
        pin.interactionState = record.interactionState
        return pin
    }

    func reopenClosed() {
        guard var closed = recentlyClosed.popLast() else { return }
        let pin = putBack(closed.record)
        for record in closed.companions where putBack(record) == nil { remember(ClosedTab(record: record)) }
        let space = space(pin?.spaceID ?? closed.record.spaceID) ?? currentSpace
        closed.record.spaceID = space.id
        closed.record.lastActive = .now
        let place = tabs[closed.record.id] == nil ? closed.place : nil
        if place == nil, closed.record.pinnedURL != nil {
            // A page a pin was closed on opens as a tab of its own: the pin
            // is in use, or was removed (and may come back in another window).
            closed.record.id = UUID()
            closed.record.pinnedURL = nil
        }
        let tab = pin ?? BrowserTab(record: closed.record)
        withAnimation(Motion.slide(0.25)) {
            if pin == nil {
                tabs[tab.id] = tab
                switch place {
                case .favorite(let index):
                    space.favorites.insert(tab.id, at: min(index, space.favorites.count))
                case .pinned(let folder, let index):
                    // Its folder may be gone.
                    if !space.pinned.insert(.tab(tab.id), parent: folder, at: index) { space.pinned.append(.tab(tab.id)) }
                case nil:
                    appendToToday(tab, in: space)
                }
            }
            // If it was closed out of a split whose partner is still here, snap it back in.
            if let splitID = closed.splitID, let existing = split(id: splitID, in: space),
               existing.tabIDs.count < SplitRecord.maxPanes,
               let anchor = existing.tabIDs.compactMap({ tabs[$0] }).first {
                let placement: SplitPlacement = closed.splitIndex.map { .at($0) } ?? .trailing
                openInSplit(tab, beside: anchor, placement: placement, focusIncoming: true)
            } else if let partnerID = closed.partnerID, let partner = tabs[partnerID], partner.spaceID == space.id,
                      split(containing: partnerID, in: space)?.tabIDs.count ?? 0 < SplitRecord.maxPanes {
                let placement: SplitPlacement = closed.splitIndex == 0 ? .leading : .trailing
                openInSplit(tab, beside: partner, placement: placement, focusIncoming: true)
            } else {
                select(tab)
            }
        }
    }

    // MARK: - Archive

    func archiveTab(_ tab: BrowserTab, save: Bool = true, reselecting: Bool = true) {
        // Pinned, closed or in another window by now.
        guard tabs[tab.id] === tab, !tab.isPinned, let space = space(tab.spaceID) else { return }
        // Local files are kept too; only a tab with no page at all is just dropped.
        if let url = tab.url, ["http", "https", "file"].contains(url.scheme?.lowercased() ?? "") {
            archive.insert(ArchivedTab(url: url, title: tab.displayTitle, archivedAt: .now, spaceID: space.id), at: 0)
            if archive.count > 500 { archive.removeLast(archive.count - 500) }
        }
        let wasSelected = space.selectedTabID == tab.id
        let otherHalf = leaveSplit(tab)
        let next = wasSelected && reselecting && otherHalf == nil ? nextTab(closing: tab, in: space) : nil
        space.forget(tab.id)
        tab.wakePicture = nil
        KeptSession.clear(for: tab.id, in: windowID)
        KeptPlace.clear(for: tab.id, in: windowID)
        teardown(tab)
        tabs[tab.id] = nil
        liveAgentServer?.tabClosed(tab.id, in: windowID)
        if wasSelected, reselecting { reselect(otherHalf ?? next ?? previousTab(in: space), in: space) }
        if wasSelected { GlassPanes.unsettle(window) }
        if save { scheduleSave() }
    }

    /// Archive Today’s Tabs, wherever it's chosen, asks first: ⇧⌘T doesn't
    /// bring them back.
    func confirmClearToday() {
        let space = currentSpace
        // Never over another question.
        guard !space.today.isEmpty, let window, window.attachedSheet == nil else { return }
        // From the menu bar, a Little Hop window can be in front of it.
        window.makeKeyAndOrderFront(nil)
        let alert = NSAlert()
        alert.messageText = "Archive all unpinned tabs in this space?"
        alert.informativeText = "You can reopen archived pages from the Library."
        alert.addButton(withTitle: "Archive All")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.askToClearToday(space) }
        }
    }

    /// Archives these unpinned tabs of a space, as it is by now: one pinned,
    /// moved away or closed (and maybe reopened) since stays as it is.
    func clearToday(_ asked: [BrowserTab], in space: Space) {
        for tab in asked where space.today.contains(tab.id) {
            archiveTab(tab, save: false, reselecting: false)
        }
        if space.selectedTabID == nil { reselect(previousTab(in: space), in: space) }
        scheduleSave()
    }

    func removeFromArchive(_ archived: ArchivedTab) {
        archive.removeAll { $0.id == archived.id }
        scheduleSave()
    }

    func restore(_ archived: ArchivedTab) {
        archive.removeAll { $0.id == archived.id }
        commandBar = nil
        let origin = selectedTab?.id
        newTab(archived.url, in: space(archived.spaceID) ?? currentSpace).openedFrom = origin
    }

    // MARK: - Pinning, folders, dragging

    func togglePin(_ tab: BrowserTab) {
        // A favorite's way down is to the pinned tabs.
        if isFavorite(tab) { return moveFavoriteToPinned(tab) }
        move(tab.id, to: tab.isPinned ? .todayStart : .pinnedEnd)
    }

    func togglePinSelected() {
        if let split = visibleSplit {
            togglePinSplit(split.id)
        } else if let tab = selectedTab {
            togglePin(tab)
        }
    }

    func returnHome(_ tab: BrowserTab) {
        if let home = tab.pinnedURL { load(home, in: tab) }
    }

    /// Its time until it archives starts now, however long ago it was opened.
    private func unpin(_ tab: BrowserTab) {
        tab.pinnedURL = nil
        tab.lastActive = .now
    }

    /// Moves a tab or folder within the current space: reordering, nesting,
    /// pinning (into the pinned area) or unpinning (into Today).
    func move(_ id: UUID, to target: DropTarget) {
        let space = currentSpace
        let fromToday = space.today.contains(id)
        let fromFavorites = space.favorites.contains(id)
        guard let moving = fromToday || fromFavorites ? PinnedNode.tab(id) : space.pinned.node(id) else { return }
        if let anchor = target.anchor {
            if anchor == id { return }
            // A folder can't go inside itself.
            if case .folder(let folder) = moving, folder.children.contains(id: anchor) { return }
        }

        var pinned = space.pinned
        var today = space.today
        var favorites = space.favorites
        if fromFavorites { favorites.removeAll { $0 == id } } else if fromToday { today.removeAll { $0 == id } } else { pinned.remove(id: id) }

        enum Place { case pinned(parent: UUID?, index: Int, open: Bool), today(Int) }
        let place: Place
        switch target {
        case .pinnedEnd:
            place = .pinned(parent: nil, index: pinned.count, open: true)
        case .todayStart:
            place = .today(0)
        case .into(let folderID):
            // Dropped on a folder: filed away, without opening it.
            guard case .folder(let folder)? = pinned.node(folderID) else { return }
            place = .pinned(parent: folderID, index: folder.children.count, open: false)
        case .firstIn(let folderID):
            guard case .folder? = pinned.node(folderID) else { return }
            place = .pinned(parent: folderID, index: 0, open: true)
        case .before(let anchor), .after(let anchor):
            let offset = target == .after(anchor) ? 1 : 0
            if let index = today.firstIndex(of: anchor) {
                place = .today(index + offset)
            } else if let location = pinned.location(of: anchor) {
                place = .pinned(parent: location.parent, index: location.index + offset, open: true)
            } else {
                return
            }
        }

        switch place {
        case .today(let index):
            guard case .tab(let tabID) = moving else { return }   // folders stay pinned
            today.insert(tabID, at: min(index, today.count))
            if let tab = tabs[tabID], tab.isPinned { unpin(tab) }
        case .pinned(let parent, let index, let open):
            if case .tab(let tabID) = moving, let tab = tabs[tabID], tab.pinnedURL == nil {
                guard let url = tab.url else { return }   // an empty tab has nothing to pin
                tab.pinnedURL = url
            }
            guard pinned.insert(moving, parent: parent, at: index, opening: open) else { return }
        }
        space.favorites = favorites
        space.pinned = pinned
        space.today = today
        scheduleSave()
    }

    func newFolder(parent: UUID? = nil) {
        let folder = Folder(name: "New Folder")
        currentSpace.pinned.insert(.folder(folder), parent: parent, at: .max)
        KeyBuffer.hold(for: "rename")
        renamingFolderID = folder.id
        scheduleSave()
    }

    func newFolder(containing tab: BrowserTab) {
        let folder = Folder(name: "New Folder")
        currentSpace.pinned.insert(.folder(folder), parent: nil, at: .max)
        move(tab.id, to: .into(folder.id))
        KeyBuffer.hold(for: "rename")
        renamingFolderID = folder.id
    }

    func newFolder(containingSplit splitID: UUID) {
        let folder = Folder(name: "New Folder")
        currentSpace.pinned.insert(.folder(folder), parent: nil, at: .max)
        moveSplit(splitID, to: .into(folder.id))
        KeyBuffer.hold(for: "rename")
        renamingFolderID = folder.id
    }

    func renameFolder(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        currentSpace.pinned.updateFolder(id) { $0.name = name.isEmpty ? "Untitled" : name }
        renamingFolderID = nil
        scheduleSave()
    }

    /// Folding the top level preserves the arrangement inside each folder.
    func setTopFolders(open: Bool) {
        let space = currentSpace
        space.pinned = space.pinned.map { node in
            guard case .folder(var folder) = node else { return node }
            folder.isOpen = open
            return .folder(folder)
        }
        scheduleSave()
    }

    func toggleFolder(_ id: UUID) {
        currentSpace.pinned.updateFolder(id) { $0.isOpen.toggle() }
        scheduleSave()
    }

    /// Deletes a folder. Its tabs aren't lost: they move to Today.
    func deleteFolder(_ id: UUID) {
        let space = currentSpace
        guard case .folder(let folder)? = space.pinned.node(id) else { return }
        var pinned = space.pinned
        pinned.remove(id: id)
        let tabIDs = folder.children.tabIDs
        for tabID in tabIDs { if let tab = tabs[tabID] { unpin(tab) } }
        space.today.insert(contentsOf: tabIDs, at: 0)
        space.pinned = pinned
        scheduleSave()
    }

    // MARK: - Spaces and profiles

    func switchToSpace(_ space: Space) {
        guard space.id != currentSpaceID else { return }
        closePeek()
        closePageViews()
        // The password card and any question were for a page in the space left.
        dropMainPasswordOffer()
        dropMainQuestion()
        let before = shownTabs(in: currentSpace)
        let focusedBefore = selectedTab?.id
        let now = Date.now
        for id in before { tabs[id]?.lastActive = now }
        currentSpaceID = space.id
        closeMainFind()
        if let tab = selectedTab {
            wake(tab)
            tab.lastActive = now
            if let split = split(of: tab) {
                for companion in split.tabIDs.compactMap({ tabs[$0] }) {
                    wake(companion)
                    companion.lastActive = now
                }
            }
        }
        let shown = shownTabs(in: space)
        GlassPanes.unsettle(window)
        screenChanged(from: before, to: shown, focusedLeaving: focusedBefore)
        flushPendingTranslations(for: shown)
        scheduleSave()
    }

    /// The next or previous space, by a swipe; it stops at the ends.
    func switchSpace(by step: Int) {
        guard let index = spaces.firstIndex(where: { $0.id == currentSpaceID }) else { return }
        let target = index + step
        guard spaces.indices.contains(target) else { return }
        withAnimation(.snappy(duration: 0.25)) { switchToSpace(spaces[target]) }
    }

    func switchToSpace(number n: Int) {
        guard n >= 1, n <= spaces.count else { return }
        switchToSpace(spaces[n - 1])
    }

    /// What a new space is called when it's given no name: its profile's,
    /// numbered if a space has that already.
    func unnamedSpaceName(profileID: UUID) -> String {
        uniqueSpaceName(profiles.first { $0.id == profileID }?.name ?? "Space")
    }

    @discardableResult
    func createSpace(name: String, tint: SpaceTint, profileID: UUID) -> Space {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let space = Space(name: name.isEmpty ? unnamedSpaceName(profileID: profileID) : name, tint: tint, profileID: profileID)
        spaces.append(space)
        switchToSpace(space)
        return space
    }

    func update(_ space: Space, name: String, tint: SpaceTint, profileID: UUID) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { space.name = name }
        space.tint = tint
        if space.profileID != profileID {
            // Its pages were signed in under the old profile; they come back under the new one.
            // A peek or a Little Hop window from the space goes too: it still
            // has the old profile's sign-ins.
            if peek?.spaceID == space.id { closePeek() }
            for (id, tab) in littleTabs where tab.spaceID == space.id { closeLittle(id) }
            for id in space.allTabIDs { if let tab = tabs[id] { sleep(tab) } }
            space.profileID = profileID
            if space.id == currentSpaceID { shownTabs(in: space).compactMap { tabs[$0] }.forEach(wake) }
        }
        scheduleSave()
    }

    /// Delete Space asks first: it can't be undone. Its tabs in Today go to
    /// the Library, as a closed window's do; its pinned tabs, favorites and
    /// folders go with it. `done`: once it's deleted.
    func confirmDelete(_ space: Space, then done: (() -> Void)? = nil) {
        // Over Edit Space, when it's asked from there; never over another question.
        guard spaces.count > 1, let window else { return }
        let host = editingSpaceID != nil ? window.attachedSheet ?? window : window
        guard host.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Delete “\(space.name)”?"
        alert.informativeText = "Its pinned tabs, favorites and folders are deleted, in every window. Its other tabs move to the Library."
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: host) { [weak self, weak space] response in
            guard response == .alertFirstButtonReturn, let self, let space, self.spaces.contains(where: { $0 === space }) else { return }
            for id in space.today { if let tab = self.tabs[id] { self.archiveTab(tab, save: false, reselecting: false) } }
            self.delete(space)
            done?()
        }
    }

    func delete(_ space: Space) {
        guard spaces.count > 1 else { return }
        if peek?.spaceID == space.id { closePeek() }
        for (id, tab) in littleTabs where tab.spaceID == space.id { closeLittle(id) }
        for id in space.allTabIDs {
            if let tab = tabs[id] {
                tab.wakePicture = nil
                KeptSession.clear(for: tab.id, in: windowID)
                KeptPlace.clear(for: tab.id, in: windowID)
                teardown(tab)
            }
            tabs[id] = nil
            liveAgentServer?.tabClosed(id, in: windowID)
        }
        spaces.removeAll { $0.id == space.id }
        liveAgentServer?.spaceDeleted(space.id)
        if currentSpaceID == space.id {
            currentSpaceID = spaces[0].id
            // Everything now on screen, a split's every pane.
            closeMainFind()
            dropMainPasswordOffer()
            closePageViews()
            GlassPanes.unsettle(window)
            let shown = shownTabs(in: currentSpace)
            for id in shown { if let tab = tabs[id] { wake(tab) } }
            screenChanged(from: [], to: shown)
        }
        scheduleSave()
    }

    /// What a new profile is called, given what was typed for its name.
    func newProfileName(_ typed: String) -> String {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Profile \(profiles.count + 1)" : name
    }

    @discardableResult
    func createProfile(named name: String) -> Profile {
        let profile = Profile(id: UUID(), name: newProfileName(name))
        profiles.append(profile)
        scheduleSave()
        return profile
    }

    func rename(_ profile: Profile, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        profiles[index].name = name
        scheduleSave()
    }

    /// Deletes a profile with its cookies, site data and history. Its spaces
    /// move to another profile.
    func delete(_ profile: Profile) {
        guard profiles.count > 1, let fallback = profiles.first(where: { $0.id != profile.id }) else { return }
        for space in spaces where space.profileID == profile.id {
            update(space, name: space.name, tint: space.tint, profileID: fallback.id)
        }
        profiles.removeAll { $0.id == profile.id }
        library.forget(profile: profile.id)
        // After any save of it still on its way, or that save would bring it back.
        Store.remove(Store.historyURL(profile.id))
        library.pendingRemovals.insert(profile.id)
        scheduleSave()
        // WebKit removes a store only once no page uses it; its last pages
        // are let go a moment after their tabs sleep.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.removePendingProfileData()
        }
    }

    /// Removes deleted profiles' site data. A profile stays on the list, which
    /// is saved, until WebKit confirms; anything left is tried again at launch.
    private func removePendingProfileData() {
        guard !library.pendingRemovals.isEmpty else { return }
        WKWebsiteDataStore.fetchAllDataStoreIdentifiers { [weak self] existing in
            guard let self else { return }
            let existing = Set(existing)
            for id in self.library.pendingRemovals {
                guard existing.contains(id) else {
                    self.library.pendingRemovals.remove(id)
                    continue
                }
                WKWebsiteDataStore.remove(forIdentifier: id) { [weak self] error in
                    if let error {
                        NSLog("Hop: a deleted profile's data is still in use; will retry (%@)", error.localizedDescription)
                        return
                    }
                    self?.library.pendingRemovals.remove(id)
                    self?.scheduleSave()
                }
            }
            self.scheduleSave()
        }
    }

    // MARK: - Icons

    /// Icons for pinned tabs and favorites no page has shown yet, such as
    /// ones brought over from another browser; a few sites at a time.
    func prefetchIcons() {
        guard !isPrivate else { return }
        let hosts = Set(tabs.values.filter { $0.favicon == nil && ($0.isPinned) }.compactMap { ($0.url ?? $0.pinnedURL)?.host()?.lowercased() })
        guard !hosts.isEmpty else { return }
        Task { [weak self] in
            var pending = Array(hosts)
            while !pending.isEmpty {
                let batch = pending.prefix(4)
                pending.removeFirst(batch.count)
                await withTaskGroup(of: (String, NSImage?).self) { group in
                    for host in batch { group.addTask { @MainActor in (host, await Favicons.prefetch(host: host)) } }
                    for await (host, image) in group {
                        guard let image, let self else { continue }
                        for tab in self.tabs.values where tab.favicon == nil && (tab.url ?? tab.pinnedURL)?.host()?.lowercased() == host {
                            tab.favicon = image
                        }
                    }
                }
            }
        }
    }

    // MARK: - Media & Audio

    func toggleMute(_ tab: BrowserTab) {
        tab.isMuted.toggle()
        if let webView = tab.webView { PageMuter.set(tab.isMuted, on: webView) }
    }

    func toggleMiniPlayerPlayPause(_ tab: BrowserTab) {
        if tab.isPlayingAudio {
            MediaCoordinator.shared.pauseFromMiniPlayer(tab)
        } else if tab.miniPlayerPaused {
            MediaCoordinator.shared.resumeFromMiniPlayer(tab)
        }
    }

    func dismissMiniPlayer(_ tab: BrowserTab) {
        MediaCoordinator.shared.releaseMiniPlayerPause(tab)
    }

    /// Background tabs currently playing audio (or paused via the mini-player) and not floating.
    var backgroundAudioTabs: [BrowserTab] {
        let visible = shownTabs(in: currentSpace)
        return tabs.values
            .filter { ($0.isPlayingAudio || $0.miniPlayerPaused) && !visible.contains($0.id) && !$0.videoFloating && $0.webView != nil }
            .sorted { ($0.audioStartedAt ?? $0.lastHeard ?? .distantPast) > ($1.audioStartedAt ?? $1.lastHeard ?? .distantPast) }
    }

    // MARK: - Floating video

    /// ⇧⌘P: the page's video floats in Hop's window, or comes back.
    func toggleFloatingVideo() {
        guard let tab = pageTab, let webView = tab.webView else { return }
        if FloatWindow.shared.holds(webView) {
            FloatWindow.shared.end()
            return
        }
        guard webView.fullscreenState == .notInFullscreen else { return }
        Task { [weak self, weak tab] in
            let answer = await FloatingVideo.run(FloatingVideo.pick(byHand: true), in: webView)
            guard let self, let tab, tab.webView === webView, webView.fullscreenState == .notInFullscreen,
                  let picture = FloatingVideo.Picture(answer) else {
                if answer != "none" { _ = await FloatingVideo.run(FloatingVideo.release, in: webView) }
                return
            }
            FloatWindow.shared.float(tab, page: webView, picture: picture, near: self.window)
        }
    }

    /// The page's own picture in picture button (see FloatingVideo.scripts).
    /// If the video is currently in HTML5 fullscreen, waits for fullscreen to
    /// finish exiting before floating (and always releases the PiP mark if it
    /// cannot float so the page is never left stuck thinking it is in PiP).
    func floatRequested(by webView: WKWebView) {
        guard let tab = allPages.first(where: { $0.webView === webView }) else { return }
        Task { [weak self, weak tab] in
            if webView.fullscreenState != .notInFullscreen {
                FullScreenControl.exitFullscreen(in: webView) {}
                for _ in 0..<40 where webView.fullscreenState != .notInFullscreen {
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
            guard let self, let tab, tab.webView === webView, webView.fullscreenState == .notInFullscreen else {
                _ = await FloatingVideo.run(FloatingVideo.release, in: webView)
                return
            }
            let answer = await FloatingVideo.run(FloatingVideo.adopt, in: webView)
            guard tab.webView === webView, webView.fullscreenState == .notInFullscreen,
                  let picture = FloatingVideo.Picture(answer) else {
                // Nothing to show: the page doesn't think it floats.
                _ = await FloatingVideo.run(FloatingVideo.release, in: webView)
                return
            }
            FloatWindow.shared.float(tab, page: webView, picture: picture, near: self.window)
        }
    }

    /// Back to the tab a floating video came from, and the video back into
    /// its page: the floating window's button, or a double-click on it.
    func returnFloatingVideo(of tab: BrowserTab) {
        // Arriving brings the video back by itself, with floating on.
        reveal(tab)
        if FloatWindow.shared.holds(tab.webView) { FloatWindow.shared.end() }
    }

    /// Brings a tab's page to the front: its window forward (out of the
    /// Dock if need be) and the tab on screen, in whichever space it is.
    /// Answers whether the tab had to be selected.
    @discardableResult
    func reveal(_ tab: BrowserTab) -> Bool {
        var selected = false
        if tabs[tab.id] === tab, !shownTabs(in: currentSpace).contains(tab.id) {
            select(tab)
            selected = true
        }
        // The page's own window (a Little Hop one), or the one it floated from.
        let pageWindow = tab.webView?.window.flatMap { $0 is FloatPanel ? FloatWindow.shared.origin : $0 }
        if let window = pageWindow ?? window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
        }
        return selected
    }

    /// As in Arc: a video playing in any tab leaving the screen floats (preferring
    /// the focused pane when a whole split leaves), and one floating from any tab
    /// arriving returns to its page. Moving focus inside the same split does nothing.
    ///
    /// Each leaving page stays in the window (floatPending) until it's known
    /// whether its video floats, so it goes straight from its pane into the
    /// floating window.
    func screenChanged(from leavingIDs: Set<UUID>, to arrivingIDs: Set<UUID>, focusedLeaving: UUID? = nil) {
        let left = leavingIDs.subtracting(arrivingIDs)
        let arrived = arrivingIDs.subtracting(leavingIDs)
        // A question on a page that's out of sight now would wait for good, and
        // so would its find bar and password card.
        for id in left {
            guard let tab = tabs[id] else { continue }
            dropQuestion(for: tab)
            closeFind(over: tab)
            if passwordTabID == id { dropMainPasswordOffer() }
        }
        for id in arrived {
            guard let tab = tabs[id] else { continue }
            // A float still being decided for it is called off.
            tab.floatGeneration += 1
            tab.floatPending = false
            // Paused from the audio bar: its own Play button works again.
            if tab.miniPlayerPaused { MediaCoordinator.shared.releaseMiniPlayerPause(tab) }
            // Back in its page at once, so the tab arrives showing it.
            if settings.floatVideos, FloatWindow.shared.holds(tab.webView) { FloatWindow.shared.end() }
        }
        guard settings.floatVideos, !left.isEmpty else { return }
        // Try the focused leaving tab first so only one video floats when a split leaves.
        var ordered = Array(left)
        if let focusedLeaving, let index = ordered.firstIndex(of: focusedLeaving) {
            ordered.remove(at: index)
            ordered.insert(focusedLeaving, at: 0)
        }
        let candidates = ordered.compactMap { tabs[$0] }.filter {
            guard let webView = $0.webView else { return false }
            return !$0.videoFloating && !$0.isFullscreen && webView.fullscreenState == .notInFullscreen
                && ($0.hasPlayingVideo || webView.isPlayingAudio)
        }
        guard !candidates.isEmpty else { return }
        for tab in candidates {
            tab.floatGeneration += 1
            tab.floatPending = true
        }
        let generations = candidates.map(\.floatGeneration)
        // A page that doesn't answer isn't kept in the window for it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            for (tab, generation) in zip(candidates, generations) where tab.floatGeneration == generation {
                tab.floatPending = false
            }
        }
        Task { [weak self] in
            var floated = false
            for (tab, generation) in zip(candidates, generations) {
                guard let self, !floated, tab.floatGeneration == generation, let webView = tab.webView else { continue }
                let answer = await FloatingVideo.run(FloatingVideo.pick(byHand: false, audible: webView.isPlayingAudio), in: webView)
                guard let picture = FloatingVideo.Picture(answer), tab.webView === webView else {
                    // Picked, but nothing to show (see FloatingVideo.release).
                    if answer != "none" { _ = await FloatingVideo.run(FloatingVideo.release, in: webView) }
                    continue
                }
                if tab.floatGeneration == generation, webView.fullscreenState == .notInFullscreen {
                    floated = true
                    FloatWindow.shared.float(tab, page: webView, picture: picture, near: self.window)
                } else {
                    // It came back while its video was on its way out.
                    _ = await FloatingVideo.run(FloatingVideo.release, in: webView)
                }
            }
            for (tab, generation) in zip(candidates, generations) where tab.floatGeneration == generation {
                tab.floatPending = false
            }
        }
    }

    /// Housekeeping's check that a tab marked floating still is.
    func reconcileFloating() {
        for tab in allPages where tab.videoFloating && !FloatWindow.shared.holds(tab.webView) {
            tab.videoFloating = false
            MediaCoordinator.shared.settleKeepAwake(for: tab)
        }
    }

    // MARK: - Sites

    /// The key a site's choices are kept under: its host, without "www.".
    static func siteKey(_ url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host(), !host.isEmpty else { return nil }
        return siteKey(host: host)
    }

    static func siteKey(host: String) -> String {
        let host = host.lowercased()
        return host.hasPrefix("www.") && host.count > 4 ? String(host.dropFirst(4)) : host
    }

    /// The site a page is part of ("example.com" for docs.example.com), or
    /// nothing for one that has none (a blank page, a file).
    static func siteName(_ url: URL?) -> String {
        siteKey(url).map { site(of: $0) } ?? ""
    }

    func prefs(for url: URL?) -> SitePrefs {
        Self.siteKey(url).flatMap { sites[$0] } ?? SitePrefs()
    }

    func updateSite(_ key: String, _ change: (inout SitePrefs) -> Void) {
        var prefs = sites[key] ?? SitePrefs()
        change(&prefs)
        sites[key] = prefs.isEmpty ? nil : prefs
        scheduleSave()
    }

    /// Whether ads are blocked on a page at this address.
    /// Private windows always block.
    func blocksAds(on url: URL?) -> Bool {
        isPrivate || (settings.blockAds && !prefs(for: url).blockerOff)
    }

    /// Whether a site can have the blocker on or off: not in a private window
    /// (always on), or with it off for every site in Settings.
    var canSwitchBlocker: Bool { !isPrivate && settings.blockAds }

    /// The blocker switched on or off for a site: its open pages reload under the new choice.
    func setBlocker(_ on: Bool, for key: String) {
        updateSite(key) { $0.blockerOff = !on }
        for tab in everyWindowsPages where Self.siteKey(tab.url) == key {
            guard let webView = tab.webView else { continue }
            Blocker.shared.tune(webView.configuration.userContentController, on: blocksAds(on: tab.url))
            Self.reload(webView, of: tab)
        }
    }

    func retuneBlocker() {
        for tab in allPages {
            guard let webView = tab.webView else { continue }
            Blocker.shared.tune(webView.configuration.userContentController, on: blocksAds(on: tab.url))
        }
    }

    /// A camera or microphone answer changed in the site panel. Blocking stops
    /// any capture the site's open pages have going, not just future asks.
    func setCapture(camera: Bool?? = .none, microphone: Bool?? = .none, for key: String) {
        updateSite(key) { prefs in
            if case .some(let value) = camera { prefs.camera = value }
            if case .some(let value) = microphone { prefs.microphone = value }
        }
        for tab in everyWindowsPages where Self.siteKey(tab.url) == key {
            guard let webView = tab.webView else { continue }
            if case .some(false) = camera { webView.setCameraCaptureState(.none) }
            if case .some(false) = microphone { webView.setMicrophoneCaptureState(.none) }
        }
    }

    /// A page asking for the camera or microphone. A remembered answer is
    /// used; otherwise only the page on screen may ask, one question at a time.
    func askForCapture(_ type: WKMediaCaptureType, host: String, tab: BrowserTab, in webView: WKWebView) async -> WKPermissionDecision {
        guard let key = Self.siteKey(URL(string: "https://" + host)) else { return .deny }
        let prefs = sites[key] ?? SitePrefs()
        let answers: [Bool?] = switch type {
        case .camera: [prefs.camera]
        case .microphone: [prefs.microphone]
        default: [prefs.camera, prefs.microphone]
        }
        if answers.contains(false) { return .deny }
        if answers.allSatisfy({ $0 == true }) { return .grant }
        guard isShowing(tab), !askingForCapture, TabController.windowToAsk(over: webView) != nil else { return .deny }
        if selectedTab !== tab, tabs[tab.id] === tab { select(tab) }

        askingForCapture = true
        defer { askingForCapture = false }
        // On a card over the page; a private window remembers nothing.
        let answer = await ask(.capture(type), site: key, tab: tab)
        if answer.remember {
            updateSite(key) { prefs in
                if type != .microphone { prefs.camera = answer.allowed }
                if type != .camera { prefs.microphone = answer.allowed }
            }
        }
        return answer.allowed ? .grant : .deny
    }

    /// The site panel's location answer. Blocking reloads the site's open
    /// pages, which ends anything still watching where you are; WebKit has
    /// no way to take back an answer from a page that has it.
    func setLocation(_ value: Bool?, for key: String) {
        updateSite(key) { $0.location = value }
        guard value == false else { return }
        for tab in everyWindowsPages where Self.siteKey(tab.url) == key {
            if let webView = tab.webView { Self.reload(webView, of: tab) }
        }
    }

    /// A page asking for your location: remembered per site, else asked,
    /// for the page in front only. Private windows never remember.
    func askForLocation(host: String, tab: BrowserTab, in webView: WKWebView) async -> WKPermissionDecision {
        guard let key = Self.siteKey(URL(string: "https://" + host)) else { return .deny }
        if let remembered = sites[key]?.location, !isPrivate { return remembered ? .grant : .deny }
        guard isShowing(tab), !askingForCapture, TabController.windowToAsk(over: webView) != nil else { return .deny }
        if selectedTab !== tab, tabs[tab.id] === tab { select(tab) }
        askingForCapture = true
        defer { askingForCapture = false }
        let answer = await ask(.location, site: key, tab: tab)
        if !isPrivate, answer.remember { updateSite(key) { $0.location = answer.allowed } }
        return answer.allowed ? .grant : .deny
    }

    /// Clears a site's cookies, storage and cache in the current space's profile.
    func clearData(for key: String) async {
        let store = dataStore(for: currentSpace.profileID)
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await store.dataRecords(ofTypes: types)
        let matching = records.filter { record in
            let name = record.displayName.lowercased()
            return name == key || name.hasSuffix("." + key) || key.hasSuffix("." + name)
        }
        await store.removeData(ofTypes: types, for: matching)
        SessionCookies.forgetSite(key, in: store)
        // The page the panel was for: a peek's, while one is open.
        if let tab = pageTab, let webView = tab.webView { Self.reload(webView, of: tab) }
    }

    // MARK: - The page in front

    func goBack() { pageTab?.webView?.goBack() }
    func goForward() { pageTab?.webView?.goForward() }
    func stopLoading() { pageTab?.webView?.stopLoading() }

    /// The pages Back or Forward leads to, nearest first; the first dozen,
    /// so the list stays one to pick from.
    func pages(forward: Bool) -> [WKBackForwardListItem] {
        guard let list = pageTab?.webView?.backForwardList else { return [] }
        return Array((forward ? list.forwardList : list.backList.reversed()).prefix(12))
    }

    /// Straight to one of them. Nothing if the page in front has changed
    /// since, and it isn't one of its pages any more.
    func go(to item: WKBackForwardListItem) {
        guard let webView = pageTab?.webView else { return }
        let list = webView.backForwardList
        guard (list.backList + list.forwardList).contains(item) else { return }
        webView.go(to: item)
    }

    func reload() {
        guard let tab = pageTab else { return }
        if let webView = tab.webView { Self.reload(webView, of: tab, byYou: true) } else { wake(tab) }
    }

    /// Reloads a page, or loads it again if there's nothing to reload: one
    /// whose first load failed has no page in WebKit at all.
    /// `byYou`: you asked for it, rather than Hop needing to.
    static func reload(_ webView: WKWebView, of tab: BrowserTab, fromOrigin: Bool = false, byYou: Bool = false) {
        // A large JSON file's page is a stand-in with nothing in it: reloading
        // it would bring back the stand-in. The address is loaded again
        // instead, so whatever is there now (the file changed, or isn't
        // large or JSON any more) is what shows.
        // (It stays a stand-in until another response answers: see TabController.)
        if let url = webView.url, tab.standInJSON.contains(TabController.withoutFragment(url)) {
            tab.jsonLoad?.cancel()
            tab.jsonLoad = nil
            tab.keptJSON = nil
            if url.isFileURL {
                WebFactory.load(url, in: webView)
            } else {
                webView.load(URLRequest(url: url, cachePolicy: fromOrigin ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy))
            }
            return
        }
        if webView.url == nil, let url = (webView as? PageView)?.failedURL ?? tab.url {
            WebFactory.load(url, in: webView)
        } else {
            let navigation = fromOrigin ? webView.reloadFromOrigin() : webView.reload()
            if byYou { tab.downloads.opened(navigation) }
        }
    }

    /// The tab an article in Reader came from: a window's tab, a Little Hop
    /// window's, or the peek, whichever it is.
    func readerTab(_ id: UUID) -> BrowserTab? {
        tabs[id] ?? littleTabs[id] ?? (peek?.id == id ? peek : nil)
    }

    /// ⇧⌘R: the article in front in Reader, or back to the page.
    func toggleReader() {
        if reader != nil {
            withAnimation(.snappy(duration: 0.2)) { reader = nil }
            return
        }
        guard let tab = pageTab, let webView = tab.webView else { return }
        let address = tab.url
        pageViewRequest += 1
        let request = pageViewRequest
        Task {
            guard let page = await Reader.page(for: tab, in: webView), pageTab === tab, tab.url == address,
                  pageViewRequest == request else { return }
            withAnimation(.snappy(duration: 0.2)) {
                source = nil
                reader = page
            }
        }
    }

    /// Reader and View Page Source show a tab's page in a view of their own.
    /// This closes them: for one tab, for everything outside `keeping`, or all.
    func closePageViews(of tab: BrowserTab? = nil, keeping kept: Set<UUID> = []) {
        func goes(_ id: UUID) -> Bool { (tab == nil || tab?.id == id) && !kept.contains(id) }
        if let page = reader, goes(page.tabID) { reader = nil }
        if let page = source, goes(page.tabID) { source = nil }
    }

    /// Reloads without anything from the cache.
    func reloadFromOrigin() {
        guard let tab = pageTab else { return }
        if let webView = tab.webView { Self.reload(webView, of: tab, fromOrigin: true, byYou: true) } else { wake(tab) }
    }

    /// The Reload button: with ⌥ alone, without the cache. VoiceOver presses
    /// a button with ⌃⌥ held, which is a plain click.
    func reloadClicked(with flags: NSEvent.ModifierFlags) {
        if flags.intersection([.command, .control, .option, .shift]) == .option { reloadFromOrigin() } else { reload() }
    }

    /// Zoom is remembered per site, as in Safari. A PDF's zoom is its own:
    /// Hop's PDF viewer (or WebKit's) zooms it directly and never saves it
    /// as the site's zoom. Nil is Actual Size: the default zoom for a page,
    /// 100% for what has its own.
    func zoom(to scale: CGFloat?) {
        guard let tab = pageTab, let webView = frontWebView else { return }
        if let pdf = tab.pdfViewer, reader?.tabID != tab.id, source?.tabID != tab.id {
            pdf.zoom(to: scale ?? 1)
            return
        }
        // The JSON tree's text size is its own too; Raw is WebKit's page.
        if let json = tab.jsonViewer, json.mode == .tree, json.document != nil, reader?.tabID != tab.id, source?.tabID != tab.id {
            json.zoom(to: scale ?? 1)
            return
        }
        let range = AppSettings.zoomRange
        let sitePage = webView === tab.webView && tab.pdfName == nil
        let wanted = scale ?? CGFloat(sitePage ? settings.defaultZoom : 1)
        let scale = min(range.upperBound, max(range.lowerBound, (wanted * 100).rounded() / 100))
        webView.pageZoom = scale
        // WebKit's PDF viewer can still report the old zoom until its next frame.
        tab.showZoom(scale)
        if sitePage, let key = Self.siteKey(tab.url) {
            updateSite(key) { $0.zoom = abs(scale - settings.defaultZoom) < 0.001 ? nil : Double(scale) }
            // The site's other open pages too, or they'd differ from what it says of
            // them. By what they show: one still loading has the next page's address.
            for other in everyWindowsPages where other !== tab && other.pdfName == nil {
                guard let page = other.webView, Self.siteKey(page.shownURL) == key else { continue }
                applySiteZoom(page, url: page.shownURL)
            }
        }
    }

    func zoom(by step: CGFloat) {
        if let tab = pageTab, let pdf = tab.pdfViewer, reader?.tabID != tab.id, source?.tabID != tab.id {
            pdf.zoom(byFactor: step > 0 ? 1.25 : 0.8)
            return
        }
        if let tab = pageTab, let json = tab.jsonViewer, json.mode == .tree, json.document != nil,
           reader?.tabID != tab.id, source?.tabID != tab.id {
            json.zoom(byStep: step > 0)
            return
        }
        guard let webView = frontWebView else { return }
        zoom(to: webView.pageZoom + step)
    }

    /// The zoom of what's in front, and whether Actual Size would change it.
    /// Nil for a PDF, which zooms itself, not as its site does.
    var frontZoom: (percent: Int, isChanged: Bool)? {
        guard let tab = pageTab, tab.pdfName == nil else { return nil }
        let scale: Double, normal: Double
        // Reader, Page Source and JSON trees zoom independently of the site.
        let isPageView = reader?.tabID == tab.id || source?.tabID == tab.id
        if !isPageView, let json = tab.jsonViewer, json.mode == .tree, json.document != nil {
            (scale, normal) = (json.fontSize / JSONViewerModel.defaultFontSize, 1)
        } else if !isPageView, Self.siteKey(tab.url) != nil {
            (scale, normal) = (prefs(for: tab.url).zoom ?? settings.defaultZoom, settings.defaultZoom)
        } else {
            // Only the view knows, and it doesn't say when that changes: the
            // percentage shown after each zoom does.
            _ = tab.zoomPercent
            normal = isPageView ? 1 : settings.defaultZoom
            // An article's own view comes a moment after the article.
            let view = frontWebView.flatMap { isPageView && $0 === tab.webView ? nil : $0 }
            scale = view.map { Double($0.pageZoom) } ?? normal
        }
        return (Int((scale * 100).rounded()), abs(scale - normal) > 0.001)
    }

    /// A page arriving on a site gets that site's zoom, or the default.
    func applySiteZoom(_ webView: WKWebView, url: URL?) {
        let zoom = CGFloat(prefs(for: url).zoom ?? settings.defaultZoom)
        if abs(webView.pageZoom - zoom) > 0.001 { webView.pageZoom = zoom }
    }

    /// The default zoom changed: open pages take it, unless their site has its own.
    func retuneZoom() {
        for tab in allPages where tab.pdfName == nil {
            guard let webView = tab.webView else { continue }
            applySiteZoom(webView, url: webView.url)
        }
    }

    func copySelectedURL() {
        guard let url = pageTab?.url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }

    /// Keeps the sidebar open, or hides it. A peeking sidebar kept open
    /// stays where it is: the page slides out from under it, then its card
    /// fades into the window.
    func toggleSidebar() {
        // Out of sight: coming in as a kept-open sidebar, not a card.
        if !sidebarVisible, !sidebarPeeking { sidebarFloating = false }
        GlassPanes.unsettle(window)
        withAnimation(Motion.slide(0.25)) {
            sidebarVisible.toggle()
            sidebarPeeking = false
        }
        // Faded at once, the card would show the page through the sidebar
        // as it slid away.
        if sidebarVisible, sidebarFloating {
            withAnimation(.easeInOut(duration: 0.2).delay(0.14)) { sidebarFloating = false }
        }
    }

    /// The hidden sidebar slides out over the page.
    func peekSidebar() {
        guard !sidebarVisible, !sidebarPeeking else { return }
        GlassPanes.unsettle(window)
        // Still out of sight, so it takes the card's look at once.
        sidebarFloating = true
        withAnimation(Motion.slide(0.22)) { sidebarPeeking = true }
    }

    /// What's showing in the focused pane: source or article while one is up
    /// for the focused tab, else the focused page. Find searches it and Print prints it.
    var frontWebView: WKWebView? {
        func shown(_ id: UUID) -> Bool { littleTabs[id] == nil || activeLittleID == id }
        let activeID = pageTab?.id
        if let page = source, page.tabID == activeID, shown(page.tabID), let view = sourceWebView { return view }
        if let page = reader, page.tabID == activeID, shown(page.tabID), let view = readerWebView { return view }
        return pageTab?.webView
    }

    /// Opens the find bar, or puts the keyboard back in the one that's open.
    func showFind() {
        guard let tab = pageTab, frontWebView != nil else { return }
        KeyBuffer.hold(for: "find")
        if showsFind(over: tab) {
            findRequests += 1
        } else {
            // Open over another window's page, it leaves that one.
            findVisible = false
            if findTabID != tab.id { forgetFindAnswer() }
            findTabID = tab.id
            findVisible = true
        }
    }

    /// Whether the find bar is over this page: the one it was opened for.
    func showsFind(over tab: BrowserTab) -> Bool { findVisible && findTabID == tab.id }

    /// The page the find bar was opened for is going.
    func closeFind(over tab: BrowserTab) {
        if showsFind(over: tab) { findVisible = false }
    }

    /// The main window shows something else: its find bar goes. A Little Hop
    /// window's stays.
    func closeMainFind() {
        if findTabID.flatMap({ littleTabs[$0] }) == nil { findVisible = false }
    }

    /// The page over which the bar gave its answer shows something else.
    func forgetFindAnswer(over tabID: UUID?) {
        if tabID == findTabID { forgetFindAnswer() }
    }

    private func forgetFindAnswer() {
        findGeneration += 1
        findMissed = false
        findCount = nil
        expectedMatch = nil
    }

    /// A search of `tab` starts. The number to answer it with, or nil if it
    /// isn't for the bar: Find Next in another window doesn't change what
    /// this one's says.
    private func startSearch(of tab: BrowserTab, backwards: Bool) -> Int? {
        guard findTabID == tab.id else { return nil }
        findGeneration += 1
        if let (query, count) = expectedMatch {
            expectedMatch = query == findQuery ? (query, count.stepped(backwards: backwards)) : nil
        }
        return findGeneration
    }

    /// What that search found. The last count stays up until the new one is
    /// in, so the bar doesn't blink as you type, but not for long.
    private func searched(_ search: Int?, found: Bool) {
        guard let search, search == findGeneration else { return }
        findMissed = !found
        guard found else { return findCount = nil }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, search == findGeneration, countedSearch != search else { return }
            findCount = nil
        }
    }

    private func counted(_ search: Int?, _ count: FindCount) {
        guard let search, search == findGeneration, findVisible else { return }
        countedSearch = search
        findCount = count
        expectedMatch = (findQuery, count)
    }

    func find(backwards: Bool) {
        if let tab = pageTab, let pdf = tab.pdfViewer,
           reader?.tabID != tab.id, source?.tabID != tab.id {
            guard !findQuery.isEmpty else {
                forgetFindAnswer()
                pdf.clearFind()
                if !showsFind(over: tab) { showFind() }
                return
            }
            let search = startSearch(of: tab, backwards: backwards)
            searched(search, found: pdf.find(findQuery, backwards: backwards) { [weak self] in self?.counted(search, $0) })
            return
        }
        // The JSON tree searches the whole file, closed values too, off the main thread.
        if let tab = pageTab, let json = tab.jsonViewer, json.mode == .tree, json.document != nil,
           reader?.tabID != tab.id, source?.tabID != tab.id {
            guard !findQuery.isEmpty else {
                forgetFindAnswer()
                json.clearFind()
                if !showsFind(over: tab) { showFind() }
                return
            }
            let search = startSearch(of: tab, backwards: backwards)
            json.find(findQuery, backwards: backwards, counted: { [weak self] in self?.counted(search, $0) },
                      done: { [weak self] in self?.searched(search, found: $0) })
            return
        }
        guard let tab = pageTab, let webView = frontWebView else { return }
        guard !findQuery.isEmpty else {
            forgetFindAnswer()
            if !showsFind(over: tab) { showFind() }
            return
        }
        let query = findQuery
        let search = startSearch(of: tab, backwards: backwards)
        let configuration = WKFindConfiguration()
        configuration.backwards = backwards
        configuration.wraps = true
        configuration.caseSensitive = false
        webView.find(query, configuration: configuration) { [weak self, weak webView] result in
            guard let self, let webView else { return }
            searched(search, found: result.matchFound)
            // Counting reads the whole page: only for the last letter typed so far.
            guard result.matchFound, search == findGeneration, findVisible else { return }
            FindCounter.count(query, in: webView) { [weak self] total, next, previous in
                guard let self, search == findGeneration else { return }
                let index = FindCounter.index(total: total, next: next, previous: previous,
                                              expected: expectedMatch?.count.index, backwards: backwards)
                counted(search, FindCount(total: total, index: index))
            }
        }
    }

    // MARK: - Told by a tab's controller

    /// `recorded`: the address the page moved to as it loaded, if any (see `didPushPage`).
    func didFinishLoading(_ tab: BrowserTab, in webView: WKWebView, recorded: URL?) {
        guard let url = webView.url, let space = space(tab.spaceID) else { return }
        if !isPrivate {
            // WebKit gives a PDF an empty title; the tab has its name.
            let title = webView.title.flatMap { $0.isEmpty ? nil : $0 } ?? tab.title
            let history = history(for: space.profileID)
            if let recorded, HistoryStore.key(recorded) == HistoryStore.key(url) {
                history.updateTitle(url, title)
            } else {
                history.record(url, title: title)
            }
            Favicons.refresh(for: tab, webView: webView)
        }
        Task { [weak tab] in
            let article = await Reader.looksLikeArticle(webView)
            if let tab, tab.webView === webView { tab.readerAvailable = article }
        }
        scheduleSave()
    }

    /// A single-page site went to another of its pages. The title is still
    /// the last page's: the new one's follows (see `titleChanged`).
    func didPushPage(_ tab: BrowserTab, url: URL) {
        guard !isPrivate, let space = space(tab.spaceID) else { return }
        history(for: space.profileID).record(url, title: "")
    }

    /// Titles tick on some sites, so a title change saves nothing by itself.
    func titleChanged(_ tab: BrowserTab) {
        guard let url = tab.url, let space = space(tab.spaceID) else { return }
        history(for: space.profileID).updateTitle(url, tab.title)
    }

    func urlChanged(_ tab: BrowserTab) {
        tab.interactionStateDirty = true
        scheduleSave()
    }

    // MARK: - Housekeeping

    /// Every minute: idle tabs sleep, and old unpinned tabs archive.
    /// Splits age as one unit (by their most recently active member) so one
    /// pane never sleeps or archives out from under its companion.
    private func tick() {
        runHousekeeping(now: .now)
    }

    func effectiveLastActive(of tab: BrowserTab, in space: Space) -> Date {
        guard let split = split(containing: tab.id, in: space) else { return tab.lastActive }
        return split.tabIDs.compactMap { tabs[$0]?.lastActive }.max() ?? tab.lastActive
    }

    private func splitHasActiveCapture(_ tab: BrowserTab, in space: Space) -> Bool {
        let ids = split(containing: tab.id, in: space)?.tabIDs ?? [tab.id]
        return ids.contains { id in
            guard let member = tabs[id] else { return false }
            if isAgentControlled(member) { return true }
            guard let webView = member.webView else { return false }
            return webView.cameraCaptureState == .active || webView.microphoneCaptureState == .active
                || downloads.isDownloading(in: webView) || member.showingDialog
        }
    }

    private func splitHasDraft(_ tab: BrowserTab, in space: Space) async -> Bool {
        let ids = split(containing: tab.id, in: space)?.tabIDs ?? [tab.id]
        for id in ids {
            guard let member = tabs[id], let webView = member.webView else { continue }
            if await Drafts.hasDraft(in: webView, frames: member.draftFrames) { return true }
        }
        return false
    }

    func runHousekeeping(now: Date = .now, sleepOverride: TimeInterval? = nil,
                         bypassMediaGrace: Bool = false, lowMemory: Bool = false) {
        reconcileFloating()
        var archived = false
        let visible = shownTabs(in: currentSpace)
        let sleepLimit: TimeInterval? = {
            if let sleepOverride {
                if let setting = settings.sleepAfter.seconds { return min(setting, sleepOverride) }
                return sleepOverride
            }
            return settings.sleepAfter.seconds
        }()
        if let limit = sleepLimit {
            for tab in tabs.values where tab.isAwake && !visible.contains(tab.id) && !tab.keepsPage {
                // Never auto-sleep Favorites or active-space Pinned tabs (other-space
                // pinned tabs still sleep normally so inactive spaces free RAM).
                if isFavorite(tab) || (tab.isPinned && tab.spaceID == currentSpaceID) { continue }
                let mediaGrace = !bypassMediaGrace && (tab.lastHeard.map { now.timeIntervalSince($0) < MediaCoordinator.pausedMediaGrace } ?? false)
                guard !mediaGrace,
                      let space = space(tab.spaceID),
                      now.timeIntervalSince(effectiveLastActive(of: tab, in: space)) >= limit,
                      !splitHasActiveCapture(tab, in: space),
                      let webView = tab.webView else { continue }
                // Music playing in a background tab keeps it awake, and so does
                // something typed into it (or a split companion) and not sent.
                webView.requestMediaPlaybackState { [weak self, weak tab] state in
                    guard state != .playing else { return }
                    Task { [weak self, weak tab] in
                        guard let self, let tab, tab.webView === webView, !tab.keepsPage,
                              !self.downloads.isDownloading(in: webView),
                              webView.fullscreenState == .notInFullscreen,
                              !self.shownTabs(in: self.currentSpace).contains(tab.id),
                              let space = self.space(tab.spaceID),
                              !self.splitHasActiveCapture(tab, in: space),
                              !(await self.splitHasDraft(tab, in: space)) else { return }
                        if lowMemory && bypassMediaGrace {
                            // Critical memory pressure: free the web process immediately
                            // without allocating Retina snapshots or waiting on JS captures.
                            self.sleep(tab, keepingState: true)
                        } else {
                            self.sleepGracefully(tab, checkDrafts: true, capturePicture: !lowMemory)
                        }
                    }
                }
            }
        }
        if let limit = settings.archiveAfter.seconds {
            for space in spaces {
                let shown = shownTabs(in: space)
                // Compute split activity up front before archiving mutates splits.
                var lastActiveFor: [UUID: Date] = [:]
                for id in space.today where !shown.contains(id) {
                    if let tab = tabs[id] { lastActiveFor[id] = effectiveLastActive(of: tab, in: space) }
                }
                for id in space.today where !shown.contains(id) {
                    guard let tab = tabs[id], let active = lastActiveFor[id], !tab.keepsPage,
                          tab.lastHeard.map({ now.timeIntervalSince($0) >= MediaCoordinator.pausedMediaGrace }) ?? true,
                          now.timeIntervalSince(active) > limit,
                          !splitHasActiveCapture(tab, in: space) else { continue }
                    guard let webView = tab.webView else {
                        archiveTab(tab, save: false)
                        archived = true
                        continue
                    }
                    // Same protection as sleeping: a call or a stream in progress stays, and a draft.
                    webView.requestMediaPlaybackState { [weak self, weak tab] state in
                        guard state != .playing else { return }
                        Task { [weak self, weak tab] in
                            guard let self, let tab, tab.webView === webView,
                                  !tab.keepsPage, webView.fullscreenState == .notInFullscreen,
                                  let space = self.space(tab.spaceID),
                                  !self.shownTabs(in: space).contains(tab.id),
                                  !self.splitHasActiveCapture(tab, in: space),
                                  !(await self.splitHasDraft(tab, in: space)) else { return }
                            self.archiveTab(tab)
                        }
                    }
                }
            }
        }
        // Saved when something changed (what's archived as it happens saves
        // itself), and every ten minutes anyway, for where pages are scrolled.
        if archived || now.timeIntervalSince(lastRoutineSave) > 600 {
            lastRoutineSave = now
            scheduleSave()
        }
    }

    /// Saves every window, at most every two seconds (see Library).
    func scheduleSave() { library.scheduleSave() }

    func saveNow() { library.saveNow() }

    /// What this window keeps of its own, when it isn't the first.
    func windowRecord(forcingInteractionState force: Bool = true) -> WindowRecord {
        WindowRecord(id: windowID, currentSpaceID: currentSpaceID,
                     spaces: spaces.map { WindowSpaceRecord(id: $0.id, today: $0.today, selectedTabID: $0.selectedTabID,
                                                            splits: $0.splits.isEmpty ? nil : $0.splits, recent: $0.recent) },
                     // Its copies of pinned tabs too, with where they'd got to.
                     tabs: tabs.values.map { $0.snapshotRecord(forcingInteractionState: force) })
    }

    var windowRecord: WindowRecord { windowRecord(forcingInteractionState: true) }
}
