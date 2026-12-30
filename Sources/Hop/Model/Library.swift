import AppKit
import SwiftUI
import WebKit

/// What every main window shares, as in Arc: profiles, settings, per-site
/// choices, the archive, history and site data, downloads, and every
/// space's name, look, profile, favorites and pinned tabs.
///
/// Each window has a browser of its own over it, with its own Today, its
/// own selection and split, and its own copy of each pinned tab and
/// favorite (a page can only be in one window). A change to a space's shared
/// parts in one window is passed on to the others' copies of that space a
/// moment later, all of a change at once; with one window open there's no
/// one to pass it to. Everything is saved together, the first window's
/// browser holding the spaces.
///
/// A private window has a library of its own, kept only in memory.
@Observable
final class Library {
    var profiles: [Profile]
    var settings: AppSettings {
        didSet {
            if settings.downloadLocation != oldValue.downloadLocation || settings.downloadFolder != oldValue.downloadFolder {
                downloads.follow(settings)
            }
            if settings.blockAds != oldValue.blockAds { browsers.forEach { $0.retuneBlocker() } }
            if settings.pdfViewer != oldValue.pdfViewer { browsers.forEach { $0.retunePDFViewers() } }
            if settings.jsonViewer != oldValue.jsonViewer { browsers.forEach { $0.retuneJSONViewers() } }
            if settings.defaultZoom != oldValue.defaultZoom {
                forgetZoomsAtDefault()
                browsers.forEach { $0.retuneZoom() }
            }
            if !isPrivate, settings.keepsMediaKeys != oldValue.keepsMediaKeys {
                MediaKeysKeeper.shared.keepsInBackground = { [weak self] in self?.settings.keepsMediaKeys ?? false }
                MediaKeysKeeper.shared.settingChanged()
            }
            if !isPrivate, settings.shortcuts != oldValue.shortcuts || settings.holdToQuit != oldValue.holdToQuit {
                applyAppWide()
            }
            if !isPrivate, settings.agentEnabled != oldValue.agentEnabled {
                syncLiveAgentServer()
            } else if !isPrivate,
                      settings.agentDeniedDomains != oldValue.agentDeniedDomains
                        || settings.agentAllowEval != oldValue.agentAllowEval {
                liveAgentServer?.settingsChanged()
            }
            scheduleSave()
        }
    }
    /// Per-site choices: blocker, zoom, camera, microphone and location.
    var sites: [String: SitePrefs]
    var archive: [ArchivedTab]
    /// Which Hop profile each browser profile was brought into ("dia:Profile 2").
    @ObservationIgnored var importedProfiles: [String: UUID]
    /// Every Hop profile each browser profile's sign-ins were brought into.
    @ObservationIgnored var importedSignIns: [String: Set<UUID>]
    /// Deleted profiles whose site data WebKit hasn't confirmed removing yet.
    @ObservationIgnored var pendingRemovals: Set<UUID>
    let downloads = DownloadManager()
    let isPrivate: Bool
    /// Live AI agent server for this non-private library (nil when disabled or private).
    private(set) var liveAgentServer: LiveAgentServer?
    /// Optional socket override for tests (`nil` uses `LiveAgentServer.defaultSocketURL()`).
    @ObservationIgnored var liveAgentSocketOverride: URL?

    /// Every main window's browser, the first window's first.
    @ObservationIgnored private(set) var browsers: [Browser] = []
    /// Windows open at the last quit, not yet opened again.
    @ObservationIgnored var windowsToRestore: [WindowRecord]
    /// What a window about to open starts with: its space, and a link or a
    /// tab dragged out of another window (page and all), and where its top
    /// left corner goes (where that tab was let go).
    struct Opening {
        var spaceID: UUID?
        var url: URL?
        var tab: BrowserTab?
        var topLeft: NSPoint?
    }
    @ObservationIgnored var opening: [UUID: Opening] = [:]

    @ObservationIgnored private var histories: [UUID: HistoryStore] = [:]
    @ObservationIgnored private var dataStores: [UUID: WKWebsiteDataStore] = [:]
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var terminateObserver: NSObjectProtocol?
    @ObservationIgnored private(set) var terminating = false
    /// Spaces changed in one window, to pass on: by space, the window it changed in.
    @ObservationIgnored private var changedSpaces: [UUID: Browser] = [:]
    @ObservationIgnored private var spacesChangedIn: Browser?
    @ObservationIgnored private var passingOn = false

    init(snapshot: Snapshot, isPrivate: Bool = false) {
        self.isPrivate = isPrivate
        var seen = Set<UUID>()
        var profiles = snapshot.profiles.filter { seen.insert($0.id).inserted }
        if profiles.isEmpty { profiles = [Profile(id: UUID(), name: "Personal")] }
        let profileIDs = Set(profiles.map(\.id))
        self.profiles = profiles
        self.settings = snapshot.settings
        self.sites = (snapshot.sites ?? [:]).filter { !$0.key.isEmpty && !$0.value.isEmpty }
        self.archive = snapshot.archive
        let importedProfiles = (snapshot.importedProfiles ?? [:]).filter { profileIDs.contains($0.value) }
        self.importedProfiles = importedProfiles
        // From before Hop noted it: taken to have come over with the rest.
        self.importedSignIns = snapshot.importedSignIns ?? importedProfiles.mapValues { [$0] }
        self.pendingRemovals = Set(snapshot.pendingRemovals ?? [])
        self.windowsToRestore = isPrivate ? [] : snapshot.windows ?? []
        downloads.follow(settings)
        guard !isPrivate else { return }
        applyAppWide()
        PDFPreviewFiles.folder.cleanUpStale()
        JSONFiles.folder.cleanUpStale()
        terminateObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                                   object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.willTerminate() }
        }
    }

    deinit {
        if let terminateObserver {
            NotificationCenter.default.removeObserver(terminateObserver)
        }
    }

    #if DEBUG
    /// Releases observers, timers, and browser references so unit tests don't
    /// accumulate leaked libraries, WebViews, or repeating timers across cases.
    func teardownForTests() {
        cancelPendingSave()
        if let liveAgentServer {
            liveAgentServer.stop()
            self.liveAgentServer = nil
        }
        if let terminateObserver {
            NotificationCenter.default.removeObserver(terminateObserver)
            self.terminateObserver = nil
        }
        let attached = browsers
        browsers.removeAll()
        for browser in attached {
            browser.teardownForTests()
        }
        histories.removeAll()
        dataStores.removeAll()
    }
    #endif

    /// A site zoomed to what is now the default has no zoom of its own, so it
    /// follows the default when that changes again.
    private func forgetZoomsAtDefault() {
        for (key, var prefs) in sites where prefs.zoom.map({ abs($0 - settings.defaultZoom) < 0.001 }) == true {
            prefs.zoom = nil
            sites[key] = prefs.isEmpty ? nil : prefs
        }
    }

    /// The first window's browser: it holds the spaces, Little Hop and links from other apps.
    var main: Browser? { browsers.first }

    func add(_ browser: Browser) {
        browsers.append(browser)
        if !isPrivate, browsers.count == 1, settings.agentEnabled {
            syncLiveAgentServer()
        }
    }

    func syncLiveAgentServer() {
        guard !isPrivate else { return }
        if settings.agentEnabled {
            if let existing = liveAgentServer {
                if !existing.isRunning { existing.start() }
                existing.settingsChanged()
            } else {
                let server = LiveAgentServer(library: self, socketURL: liveAgentSocketOverride)
                liveAgentServer = server
                server.start()
            }
        } else if let existing = liveAgentServer {
            existing.stop()
            liveAgentServer = nil
        }
    }

    /// A window's browser let go: another main window's, or a private one's
    /// (which is its library's only one), so nothing of it stays in memory.
    func remove(_ browser: Browser) {
        guard browser !== main || isPrivate else { return }
        browsers.removeAll { $0 === browser }
    }

    /// Unit tests' browsers keep no website data on disk: each makes a
    /// profile of its own, and each profile's store would stay behind.
    nonisolated(unsafe) static var keepsNoWebsiteData = false

    func dataStore(for profileID: UUID) -> WKWebsiteDataStore {
        if let store = dataStores[profileID] { return store }
        let store = isPrivate || Self.keepsNoWebsiteData ? WKWebsiteDataStore.nonPersistent()
            : WKWebsiteDataStore(forIdentifier: profileID)
        dataStores[profileID] = store
        if !isPrivate, !Self.keepsNoWebsiteData { SessionCookies.keep(store) }
        return store
    }

    func history(for profileID: UUID) -> HistoryStore {
        if let history = histories[profileID] { return history }
        let history = HistoryStore(profileID: profileID, persistent: !isPrivate)
        histories[profileID] = history
        return history
    }

    /// A deleted profile's store and history let go.
    func forget(profile id: UUID) {
        dataStores[id] = nil
        histories[id] = nil
        SessionCookies.forget(profileID: id)
    }

    /// A private window closing: nothing of it stays.
    func forgetEverything() {
        dataStores = [:]
        histories = [:]
    }

    // MARK: - Passing changes between windows

    /// A space's shared parts changed in one window.
    func spaceChanged(_ id: UUID, in browser: Browser) {
        guard browsers.count > 1, !passingOn else { return }
        changedSpaces[id] = browser
        passOnSoon()
    }

    /// Spaces were added, removed or reordered in one window.
    func spacesChanged(in browser: Browser) {
        guard browsers.count > 1, !passingOn else { return }
        spacesChangedIn = browser
        passOnSoon()
    }

    /// Once the change is complete: a move takes a tab out of one list and
    /// puts it in another, and the other windows see only where it ended up.
    private func passOnSoon() {
        DispatchQueue.main.async { [weak self] in self?.passOnNow() }
    }

    /// Passes on what's waiting now: before work that reads every space
    /// (moving over, moving tabs between spaces), so it never starts from a
    /// copy another window has just changed. All spaces changed in one source
    /// window arrive at each receiving window as a single batch.
    func passOnNow() {
        guard !passingOn else { return }
        passingOn = true
        defer { passingOn = false }
        if let source = spacesChangedIn {
            spacesChangedIn = nil
            for browser in browsers where browser !== source { browser.receiveSpaces(from: source) }
        }
        let changed = changedSpaces
        changedSpaces = [:]
        var batches: [(source: Browser, spaceIDs: Set<UUID>)] = []
        var indexBySource: [ObjectIdentifier: Int] = [:]
        for (id, source) in changed {
            let key = ObjectIdentifier(source)
            if let index = indexBySource[key] {
                batches[index].spaceIDs.insert(id)
            } else {
                indexBySource[key] = batches.count
                batches.append((source, [id]))
            }
        }
        for batch in batches {
            for browser in browsers where browser !== batch.source {
                browser.receive(spaceIDs: batch.spaceIDs, from: batch.source)
            }
        }
    }

    // MARK: - Saving

    /// Saves at most every two seconds, however often things change.
    func scheduleSave() {
        guard saveTask == nil, !isPrivate else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            // Saved already (saveNow), meanwhile.
            guard !Task.isCancelled else { return }
            self?.saveTask = nil
            self?.save(waiting: false)
        }
    }

    /// Cancels any debounced save (used when tests reset the scratch data folder).
    func cancelPendingSave() {
        saveTask?.cancel()
        saveTask = nil
    }

    /// Saves now, as Hop quits (and in tests).
    func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        save(waiting: true)
    }

    private func save(waiting: Bool) {
        guard !isPrivate, let main else { return }
        // Whatever another window changed in a shared space, in first.
        passOnNow()
        let windows = browsers.dropFirst().map { $0.windowRecord(forcingInteractionState: waiting) } + windowsToRestore
        let snapshot = Snapshot(profiles: profiles, spaces: main.spaces.map(\.record),
                                tabs: main.tabs.values.map { $0.snapshotRecord(forcingInteractionState: waiting) },
                                currentSpaceID: main.currentSpaceID, archive: archive, settings: settings,
                                pendingRemovals: pendingRemovals.isEmpty ? nil : Array(pendingRemovals),
                                sites: sites.isEmpty ? nil : sites,
                                importedProfiles: importedProfiles.isEmpty ? nil : importedProfiles,
                                importedSignIns: importedSignIns,
                                windows: windows.isEmpty ? nil : windows)
        if waiting { Store.saveNow(snapshot, to: Store.stateURL) } else { Store.save(snapshot, to: Store.stateURL) }
    }

    /// Settings for the whole app, not one window: the first window's
    /// library has them (a private window's copy doesn't count).
    private func applyAppWide() {
        Shortcuts.shared.load(settings.shortcuts)
        QuitGuard.isOn = settings.holdToQuit
        MediaKeysKeeper.shared.keepsInBackground = { [weak self] in self?.settings.keepsMediaKeys ?? false }
    }

    private func willTerminate() {
        // Windows closing as the app quits keep their tabs for next time.
        terminating = true
        liveAgentServer?.stop()
        liveAgentServer = nil
        for browser in browsers { browser.selectedTab?.lastActive = .now }
        saveNow()
        for history in histories.values { history.saveNow() }
        SessionCookies.flushOnQuit()
        KeptPicture.cleanUp()
        PDFPreviewFiles.folder.cleanUp()
        JSONFiles.folder.cleanUp()
        // Last, as a slow disk can keep it waiting.
        DownloadManager.finishForQuit()
    }
}
