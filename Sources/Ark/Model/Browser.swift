import AppKit
import SwiftUI
import WebKit

enum CommandBarMode: Hashable {
    /// ⌘T: whatever is chosen opens in a new tab.
    case newTab
    /// ⌘L: whatever is chosen replaces the current tab's page.
    case editCurrent
}

/// Where a dragged sidebar item lands.
enum DropTarget: Equatable {
    case before(UUID), after(UUID), into(UUID), pinnedEnd, todayStart

    var anchor: UUID? {
        switch self {
        case .before(let id), .after(let id), .into(let id): id
        case .pinnedEnd, .todayStart: nil
        }
    }
}

struct DropIndicator: Equatable {
    enum Position { case before, after, into }
    var anchor: UUID
    var position: Position
}

/// Everything the window shows, and every change to it.
///
/// Observation is per property: a row reads its own tab's title, so a ticking
/// title redraws that row and nothing else.
@Observable
final class Browser {
    var profiles: [Profile]
    var spaces: [Space]
    var tabs: [UUID: BrowserTab]
    var currentSpaceID: UUID
    var archive: [ArchivedTab]
    var settings: AppSettings {
        didSet { scheduleSave() }
    }

    // On screen right now; never saved.
    var commandBar: CommandBarMode?
    var findVisible = false
    var findQuery = ""
    var findMissed = false
    var sidebarVisible = true
    var renamingFolderID: UUID?
    var editingSpaceID: UUID?
    var creatingSpace = false
    var dropIndicator: DropIndicator?

    let downloads = DownloadManager()

    @ObservationIgnored var draggingID: UUID?
    @ObservationIgnored private var histories: [UUID: HistoryStore] = [:]
    @ObservationIgnored private var dataStores: [UUID: WKWebsiteDataStore] = [:]
    @ObservationIgnored private var recentlyClosed: [TabRecord] = []
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var clock: Timer?
    @ObservationIgnored private var pendingRemovals: Set<UUID> = []

    // MARK: - Launch

    static func load() -> Browser {
        let url = Store.stateURL
        if let data = try? Data(contentsOf: url) {
            if let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) {
                return Browser(snapshot: snapshot)
            }
            Store.setAside(url)
        }
        let profile = Profile(id: UUID(), name: "Personal")
        let space = SpaceRecord(id: UUID(), name: "Personal", tint: .blue, profileID: profile.id,
                                pinned: [], today: [], selectedTabID: nil)
        return Browser(snapshot: Snapshot(profiles: [profile], spaces: [space], tabs: [],
                                          currentSpaceID: space.id, archive: [], settings: AppSettings()))
    }

    private init(snapshot: Snapshot) {
        // A damaged or hand-edited file is made consistent before anything
        // relies on it: every id once, every tab in exactly one list, of its
        // own space.
        var seenProfiles = Set<UUID>()
        var profiles = snapshot.profiles.filter { seenProfiles.insert($0.id).inserted }
        if profiles.isEmpty { profiles = [Profile(id: UUID(), name: "Personal")] }
        let profileIDs = Set(profiles.map(\.id))

        var seenSpaces = Set<UUID>()
        var spaces = snapshot.spaces.filter { seenSpaces.insert($0.id).inserted }.map(Space.init(record:))
        if spaces.isEmpty { spaces = [Space(name: "Personal", tint: .blue, profileID: profiles[0].id)] }
        for space in spaces where !profileIDs.contains(space.profileID) {
            space.profileID = profiles[0].id
        }

        let spaceIDs = Set(spaces.map(\.id))
        var tabs: [UUID: BrowserTab] = [:]
        for record in snapshot.tabs where spaceIDs.contains(record.spaceID) && tabs[record.id] == nil {
            tabs[record.id] = BrowserTab(record: record)
        }
        var claimed = Set<UUID>()
        for space in spaces {
            space.pinned = space.pinned.pruned { id in tabs[id]?.spaceID == space.id && claimed.insert(id).inserted }
            space.today = space.today.filter { id in tabs[id]?.spaceID == space.id && claimed.insert(id).inserted }
            if let selected = space.selectedTabID, !space.allTabIDs.contains(selected) { space.selectedTabID = nil }
        }
        tabs = tabs.filter { claimed.contains($0.key) }
        self.pendingRemovals = Set(snapshot.pendingRemovals ?? [])

        self.profiles = profiles
        self.spaces = spaces
        self.tabs = tabs
        self.currentSpaceID = spaceIDs.contains(snapshot.currentSpaceID) ? snapshot.currentSpaceID : spaces[0].id
        self.archive = snapshot.archive
        self.settings = snapshot.settings
        start()
        #if DEBUG
        Browser.debugShared = self
        #endif
    }

    #if DEBUG
    /// For DebugSnapshot only.
    static weak var debugShared: Browser?
    #endif

    private func start() {
        if let tab = selectedTab { wake(tab) }
        clock = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.willTerminate() }
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            self?.tick()
        }
        removePendingProfileData()
    }

    // MARK: - Lookups

    var currentSpace: Space { space(currentSpaceID) ?? spaces[0] }
    var selectedTab: BrowserTab? { currentSpace.selectedTabID.flatMap { tabs[$0] } }

    func space(_ id: UUID) -> Space? { spaces.first { $0.id == id } }

    func dataStore(for profileID: UUID) -> WKWebsiteDataStore {
        if let store = dataStores[profileID] { return store }
        let store = WKWebsiteDataStore(forIdentifier: profileID)
        dataStores[profileID] = store
        return store
    }

    func history(for profileID: UUID) -> HistoryStore {
        if let history = histories[profileID] { return history }
        let history = HistoryStore(profileID: profileID)
        histories[profileID] = history
        return history
    }

    // MARK: - Waking and sleeping

    /// Gives a tab its web view, restoring where it was.
    func wake(_ tab: BrowserTab) {
        guard tab.webView == nil, let space = space(tab.spaceID) else { return }
        let webView = WebFactory.makeWebView(dataStore: dataStore(for: space.profileID))
        attach(webView, to: tab)
        if let state = tab.interactionState {
            tab.interactionState = nil
            webView.interactionState = state
        } else if let url = tab.url ?? tab.pinnedURL {
            WebFactory.load(url, in: webView)
        }
    }

    private func attach(_ webView: WKWebView, to tab: BrowserTab) {
        tab.controller = TabController(tab: tab, browser: self, webView: webView)
        tab.webView = webView
    }

    /// Lets go of a tab's web view; it keeps its address and history.
    func sleep(_ tab: BrowserTab, keepingState: Bool = true) {
        // Forgetting applies to a tab that's already asleep too.
        if !keepingState { tab.interactionState = nil }
        guard let webView = tab.webView else { return }
        if keepingState { tab.interactionState = webView.interactionState as? Data }
        teardown(tab)
    }

    private func teardown(_ tab: BrowserTab) {
        tab.controller?.detach()
        tab.controller = nil
        tab.webView?.removeFromSuperview()
        tab.webView = nil
        tab.isLoading = false
        tab.progress = 0
    }

    // MARK: - Opening and selecting

    func select(_ tab: BrowserTab) {
        let previous = selectedTab
        if tab.spaceID != currentSpaceID { currentSpaceID = tab.spaceID }
        guard let space = space(tab.spaceID) else { return }
        // A tab's clock starts when you leave it, not when you arrived.
        previous?.lastActive = .now
        wake(tab)
        tab.lastActive = .now
        space.selectedTabID = tab.id
        findVisible = false
        scheduleSave()
    }

    @discardableResult
    func newTab(_ url: URL?, in space: Space? = nil, select shouldSelect: Bool = true) -> BrowserTab {
        let space = space ?? currentSpace
        let tab = BrowserTab(spaceID: space.id, url: url)
        tabs[tab.id] = tab
        space.today.insert(tab.id, at: 0)
        if shouldSelect { select(tab) } else { wake(tab) }
        scheduleSave()
        return tab
    }

    func load(_ url: URL, in tab: BrowserTab) {
        tab.url = url
        tab.interactionState = nil
        if let webView = tab.webView { WebFactory.load(url, in: webView) } else { wake(tab) }
        scheduleSave()
    }

    func open(_ url: URL, mode: CommandBarMode) {
        commandBar = nil
        if mode == .editCurrent, let tab = selectedTab { load(url, in: tab) } else { newTab(url) }
    }

    func showCommandBar(_ mode: CommandBarMode) {
        commandBar = mode == .editCurrent && selectedTab == nil ? .newTab : mode
    }

    /// A link from another app.
    func openExternal(_ url: URL) { newTab(url) }

    /// ⌘-click: a new tab that loads without taking the focus.
    func openInBackground(_ url: URL, from opener: BrowserTab) {
        guard let space = space(opener.spaceID) else { return }
        newTab(url, in: space, select: false)
    }

    /// A popup the page opened becomes a tab, keeping its link to its opener
    /// (sign-in windows need it).
    func adopt(_ webView: WKWebView, openedBy opener: BrowserTab, url: URL?, background: Bool) {
        guard let space = space(opener.spaceID) else { return }
        let tab = BrowserTab(spaceID: space.id, url: url)
        tab.openerID = opener.id
        tabs[tab.id] = tab
        space.today.insert(tab.id, at: 0)
        attach(webView, to: tab)
        if !background { select(tab) }
        scheduleSave()
    }

    func selectAdjacent(_ step: Int) {
        let order = currentSpace.allTabIDs.compactMap { tabs[$0] }
        guard !order.isEmpty else { return }
        guard let current = selectedTab, let index = order.firstIndex(where: { $0 === current }) else {
            select(step > 0 ? order[0] : order[order.count - 1])
            return
        }
        select(order[((index + step) % order.count + order.count) % order.count])
    }

    /// ⌘1–⌘8 pick that tab; ⌘9 the last.
    func selectTab(number n: Int) {
        let order = currentSpace.allTabIDs.compactMap { tabs[$0] }
        guard !order.isEmpty else { return }
        if n == 9 { select(order[order.count - 1]) } else if n <= order.count { select(order[n - 1]) }
    }

    // MARK: - Closing

    func close(_ tab: BrowserTab) {
        guard let space = space(tab.spaceID) else { return }
        let wasSelected = space.selectedTabID == tab.id
        let next = wasSelected ? neighbor(of: tab, in: space) : nil
        if tab.isPinned {
            // As in Arc, a pinned tab stays pinned: closing it unloads it and
            // sends it back to its pinned page.
            sleep(tab, keepingState: false)
            tab.url = tab.pinnedURL
        } else {
            recentlyClosed.append(tab.record)
            if recentlyClosed.count > 30 { recentlyClosed.removeFirst() }
            space.today.removeAll { $0 == tab.id }
            teardown(tab)
            tabs[tab.id] = nil
        }
        if wasSelected {
            let opener = tab.openerID.flatMap { tabs[$0] }.flatMap { $0.spaceID == space.id ? $0 : nil }
            reselect(opener ?? next, in: space)
        }
        scheduleSave()
    }

    /// The tab a space shows next. A space that isn't on screen only
    /// remembers it: a popup closing in the background doesn't pull you there.
    private func reselect(_ tab: BrowserTab?, in space: Space) {
        if space.id == currentSpaceID, let tab {
            select(tab)
        } else {
            space.selectedTabID = tab?.id
        }
    }

    func closeSelected() {
        if commandBar != nil { commandBar = nil; return }
        if let tab = selectedTab { close(tab) }
    }

    /// Removes a pinned tab for good.
    func remove(_ tab: BrowserTab) {
        guard let space = space(tab.spaceID) else { return }
        let wasSelected = space.selectedTabID == tab.id
        let next = wasSelected ? neighbor(of: tab, in: space) : nil
        space.pinned.remove(id: tab.id)
        space.today.removeAll { $0 == tab.id }
        teardown(tab)
        tabs[tab.id] = nil
        if wasSelected { reselect(next, in: space) }
        scheduleSave()
    }

    func reopenClosed() {
        guard var record = recentlyClosed.popLast() else { return }
        let space = space(record.spaceID) ?? currentSpace
        record.spaceID = space.id
        record.pinnedURL = nil
        record.lastActive = .now
        let tab = BrowserTab(record: record)
        tabs[tab.id] = tab
        space.today.insert(tab.id, at: 0)
        select(tab)
    }

    /// The tab to show after this one goes: preferably one that's awake,
    /// below it first, then above.
    private func neighbor(of tab: BrowserTab, in space: Space) -> BrowserTab? {
        let order = space.allTabIDs
        guard let index = order.firstIndex(of: tab.id) else { return nil }
        let candidates = (Array(order[(index + 1)...]) + order[..<index].reversed()).compactMap { tabs[$0] }
        return candidates.first(where: \.isAwake) ?? candidates.first
    }

    // MARK: - Archive

    func archiveTab(_ tab: BrowserTab, save: Bool = true) {
        guard !tab.isPinned, let space = space(tab.spaceID) else { return }
        // Local files are kept too; only a tab with no page at all is just dropped.
        if let url = tab.url, ["http", "https", "file"].contains(url.scheme?.lowercased() ?? "") {
            archive.insert(ArchivedTab(url: url, title: tab.displayTitle, archivedAt: .now, spaceID: space.id), at: 0)
            if archive.count > 500 { archive.removeLast(archive.count - 500) }
        }
        if space.selectedTabID == tab.id { space.selectedTabID = nil }
        space.today.removeAll { $0 == tab.id }
        teardown(tab)
        tabs[tab.id] = nil
        if save { scheduleSave() }
    }

    /// Archives every unpinned tab in the current space.
    func clearToday() {
        for id in currentSpace.today {
            if let tab = tabs[id] { archiveTab(tab, save: false) }
        }
        scheduleSave()
    }

    func restore(_ archived: ArchivedTab) {
        archive.removeAll { $0.id == archived.id }
        commandBar = nil
        newTab(archived.url, in: space(archived.spaceID) ?? currentSpace)
    }

    // MARK: - Pinning, folders, dragging

    func togglePin(_ tab: BrowserTab) {
        move(tab.id, to: tab.isPinned ? .todayStart : .pinnedEnd)
    }

    func togglePinSelected() {
        if let tab = selectedTab { togglePin(tab) }
    }

    func returnHome(_ tab: BrowserTab) {
        if let home = tab.pinnedURL { load(home, in: tab) }
    }

    /// Moves a tab or folder within the current space: reordering, nesting,
    /// pinning (into the pinned area) or unpinning (into Today).
    func move(_ id: UUID, to target: DropTarget) {
        let space = currentSpace
        let fromToday = space.today.contains(id)
        guard let moving = fromToday ? PinnedNode.tab(id) : space.pinned.node(id) else { return }
        if let anchor = target.anchor {
            if anchor == id { return }
            // A folder can't go inside itself.
            if case .folder(let folder) = moving, folder.children.contains(id: anchor) { return }
        }

        var pinned = space.pinned
        var today = space.today
        if fromToday { today.removeAll { $0 == id } } else { pinned.remove(id: id) }

        enum Place { case pinned(parent: UUID?, index: Int), today(Int) }
        let place: Place
        switch target {
        case .pinnedEnd:
            place = .pinned(parent: nil, index: pinned.count)
        case .todayStart:
            place = .today(0)
        case .into(let folderID):
            guard case .folder(let folder)? = pinned.node(folderID) else { return }
            place = .pinned(parent: folderID, index: folder.children.count)
        case .before(let anchor), .after(let anchor):
            let offset = target == .after(anchor) ? 1 : 0
            if let index = today.firstIndex(of: anchor) {
                place = .today(index + offset)
            } else if let location = pinned.location(of: anchor) {
                place = .pinned(parent: location.parent, index: location.index + offset)
            } else {
                return
            }
        }

        switch place {
        case .today(let index):
            guard case .tab(let tabID) = moving else { return }   // folders stay pinned
            today.insert(tabID, at: min(index, today.count))
            tabs[tabID]?.pinnedURL = nil
        case .pinned(let parent, let index):
            if case .tab(let tabID) = moving, let tab = tabs[tabID], tab.pinnedURL == nil {
                guard let url = tab.url else { return }   // an empty tab has nothing to pin
                tab.pinnedURL = url
            }
            guard pinned.insert(moving, parent: parent, at: index) else { return }
        }
        space.pinned = pinned
        space.today = today
        scheduleSave()
    }

    func newFolder(parent: UUID? = nil) {
        let folder = Folder(name: "New Folder")
        currentSpace.pinned.insert(.folder(folder), parent: parent, at: .max)
        renamingFolderID = folder.id
        scheduleSave()
    }

    func newFolder(containing tab: BrowserTab) {
        let folder = Folder(name: "New Folder")
        currentSpace.pinned.insert(.folder(folder), parent: nil, at: .max)
        move(tab.id, to: .into(folder.id))
        renamingFolderID = folder.id
    }

    func renameFolder(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        currentSpace.pinned.updateFolder(id) { $0.name = name.isEmpty ? "Untitled" : name }
        renamingFolderID = nil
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
        for tabID in folder.children.tabIDs {
            tabs[tabID]?.pinnedURL = nil
            space.today.insert(tabID, at: 0)
        }
        space.pinned = pinned
        scheduleSave()
    }

    // MARK: - Spaces and profiles

    func switchToSpace(_ space: Space) {
        guard space.id != currentSpaceID else { return }
        selectedTab?.lastActive = .now
        currentSpaceID = space.id
        findVisible = false
        if let tab = selectedTab {
            wake(tab)
            tab.lastActive = .now
        }
        scheduleSave()
    }

    func switchToSpace(number n: Int) {
        guard n >= 1, n <= spaces.count else { return }
        switchToSpace(spaces[n - 1])
    }

    @discardableResult
    func createSpace(name: String, tint: SpaceTint, profileID: UUID) -> Space {
        let space = Space(name: name.isEmpty ? "Space \(spaces.count + 1)" : name, tint: tint, profileID: profileID)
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
            for id in space.allTabIDs { if let tab = tabs[id] { sleep(tab) } }
            space.profileID = profileID
            if space.id == currentSpaceID, let tab = selectedTab { wake(tab) }
        }
        scheduleSave()
    }

    func delete(_ space: Space) {
        guard spaces.count > 1 else { return }
        for id in space.allTabIDs {
            if let tab = tabs[id] { teardown(tab) }
            tabs[id] = nil
        }
        spaces.removeAll { $0.id == space.id }
        if currentSpaceID == space.id {
            currentSpaceID = spaces[0].id
            if let tab = selectedTab { wake(tab) }
        }
        scheduleSave()
    }

    @discardableResult
    func createProfile(named name: String) -> Profile {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = Profile(id: UUID(), name: name.isEmpty ? "Profile \(profiles.count + 1)" : name)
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
        dataStores[profile.id] = nil
        histories[profile.id] = nil
        try? FileManager.default.removeItem(at: Store.historyURL(profile.id))
        pendingRemovals.insert(profile.id)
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
        guard !pendingRemovals.isEmpty else { return }
        WKWebsiteDataStore.fetchAllDataStoreIdentifiers { [weak self] existing in
            guard let self else { return }
            let existing = Set(existing)
            for id in self.pendingRemovals {
                guard existing.contains(id) else {
                    self.pendingRemovals.remove(id)
                    continue
                }
                WKWebsiteDataStore.remove(forIdentifier: id) { [weak self] error in
                    if let error {
                        NSLog("Ark: a deleted profile's data is still in use; will retry (%@)", error.localizedDescription)
                        return
                    }
                    self?.pendingRemovals.remove(id)
                    self?.scheduleSave()
                }
            }
            self.scheduleSave()
        }
    }

    // MARK: - The page in front

    func goBack() { selectedTab?.webView?.goBack() }
    func goForward() { selectedTab?.webView?.goForward() }
    func stopLoading() { selectedTab?.webView?.stopLoading() }

    func reload() {
        guard let tab = selectedTab else { return }
        if let webView = tab.webView { webView.reload() } else { wake(tab) }
    }

    func zoom(to scale: CGFloat) { selectedTab?.webView?.pageZoom = scale }

    func zoom(by step: CGFloat) {
        guard let webView = selectedTab?.webView else { return }
        webView.pageZoom = min(3, max(0.5, webView.pageZoom + step))
    }

    func copySelectedURL() {
        guard let url = selectedTab?.url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }

    func toggleSidebar() {
        withAnimation(.easeInOut(duration: 0.2)) { sidebarVisible.toggle() }
    }

    func showFind() {
        guard selectedTab?.webView != nil else { return }
        findVisible = true
    }

    func find(backwards: Bool) {
        guard let webView = selectedTab?.webView else { return }
        guard !findQuery.isEmpty else {
            findMissed = false
            showFind()
            return
        }
        let configuration = WKFindConfiguration()
        configuration.backwards = backwards
        configuration.wraps = true
        configuration.caseSensitive = false
        webView.find(findQuery, configuration: configuration) { [weak self] result in
            self?.findMissed = !result.matchFound
        }
    }

    // MARK: - Told by a tab's controller

    func didFinishLoading(_ tab: BrowserTab, in webView: WKWebView) {
        guard let url = webView.url, let space = space(tab.spaceID) else { return }
        history(for: space.profileID).record(url, title: webView.title ?? tab.title)
        Favicons.refresh(for: tab, webView: webView)
        scheduleSave()
    }

    /// Titles tick on some sites, so a title change saves nothing by itself.
    func titleChanged(_ tab: BrowserTab) {
        guard let url = tab.url, let space = space(tab.spaceID) else { return }
        history(for: space.profileID).updateTitle(url, tab.title)
    }

    func urlChanged(_ tab: BrowserTab) { scheduleSave() }

    // MARK: - Housekeeping

    /// Every minute: idle tabs sleep, and old unpinned tabs archive.
    private func tick() {
        let now = Date.now
        let visible = selectedTab?.id
        if let limit = settings.sleepAfter.seconds {
            for tab in tabs.values where tab.isAwake && tab.id != visible && now.timeIntervalSince(tab.lastActive) > limit {
                guard let webView = tab.webView,
                      webView.cameraCaptureState != .active, webView.microphoneCaptureState != .active
                else { continue }
                // Music playing in a background tab keeps it awake.
                webView.requestMediaPlaybackState { [weak self, weak tab] state in
                    guard let self, let tab, state != .playing, tab.id != self.selectedTab?.id else { return }
                    self.sleep(tab)
                }
            }
        }
        if let limit = settings.archiveAfter.seconds {
            for space in spaces {
                for id in space.today where id != space.selectedTabID {
                    guard let tab = tabs[id], now.timeIntervalSince(tab.lastActive) > limit else { continue }
                    guard let webView = tab.webView else {
                        archiveTab(tab, save: false)
                        continue
                    }
                    // Same protection as sleeping: a call or a stream in progress stays.
                    if webView.cameraCaptureState == .active || webView.microphoneCaptureState == .active { continue }
                    webView.requestMediaPlaybackState { [weak self, weak tab] state in
                        guard let self, let tab, state != .playing,
                              self.space(tab.spaceID)?.selectedTabID != tab.id else { return }
                        self.archiveTab(tab)
                    }
                }
            }
        }
        scheduleSave()
    }

    private func willTerminate() {
        selectedTab?.lastActive = .now
        saveNow()
        for history in histories.values { history.saveNow() }
    }

    /// Saves at most every two seconds, however often things change.
    func scheduleSave() {
        guard saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.saveTask = nil
            self?.saveNow()
        }
    }

    func saveNow() {
        let snapshot = Snapshot(profiles: profiles, spaces: spaces.map(\.record), tabs: tabs.values.map(\.record),
                                currentSpaceID: currentSpaceID, archive: archive, settings: settings,
                                pendingRemovals: pendingRemovals.isEmpty ? nil : Array(pendingRemovals))
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        Store.write(data, to: Store.stateURL)
    }
}
