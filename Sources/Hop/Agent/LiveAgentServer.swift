import AppKit
import Foundation
import HopAgent
import Observation
import WebKit

/// Window-scoped tab identity so shared pinned/favorite tabs in separate windows
/// never collide in agent ownership, banners, or teardown.
struct LiveTabKey: Hashable, Sendable {
    let windowID: UUID
    let tabID: UUID
}

/// User's decision from the live agent consent prompt (or test hook).
struct AgentApprovalDecision: Sendable {
    var approved: Bool
    var scope: AgentLiveScope
    var readOnly: Bool
    var allowEval: Bool
    var allowFiles: Bool
    var debug: Bool

    static let denied = AgentApprovalDecision(
        approved: false,
        scope: .agentSpace,
        readOnly: true,
        allowEval: false,
        allowFiles: false,
        debug: false
    )
}

/// Snapshot of an active live agent session shown in Settings › Agents and the takeover banner.
struct LiveSessionRecord: Identifiable, Equatable, Sendable {
    let id: UUID
    let clientName: String
    let ancestrySummary: String
    let scope: AgentLiveScope
    let spaceID: UUID?
    let spaceName: String?
    let readOnly: Bool
    let allowEval: Bool
    let debug: Bool
    let paused: Bool
    let createdAt: Date

    var dto: LiveSessionInfo {
        LiveSessionInfo(
            sessionId: id.uuidString,
            clientName: clientName,
            scope: scope,
            spaceId: spaceID?.uuidString,
            spaceName: spaceName,
            readOnly: readOnly,
            allowEval: allowEval,
            debug: debug,
            paused: paused,
            createdAt: createdAt.timeIntervalSince1970
        )
    }
}

/// The agents on a tab, as its banner and sidebar row show them: the ones
/// working, or all of them once every one is paused.
struct TabAgents: Equatable, Sendable {
    let sessions: [LiveSessionRecord]
    let paused: Bool

    /// `nil` when no agent is on the tab.
    init?(_ all: [LiveSessionRecord]) {
        guard !all.isEmpty else { return nil }
        let working = all.filter { !$0.paused }
        paused = working.isEmpty
        sessions = paused ? all : working
    }

    /// Only when none of them can change anything.
    var readOnly: Bool { sessions.allSatisfy(\.readOnly) }

    /// "Claude", "Claude and Codex", or "Claude (2) and Codex" for two of a kind.
    var names: String {
        var counts: [(name: String, count: Int)] = []
        for session in sessions {
            if let index = counts.firstIndex(where: { $0.name == session.clientName }) {
                counts[index].count += 1
            } else {
                counts.append((session.clientName, 1))
            }
        }
        return counts.map { $0.count == 1 ? $0.name : "\($0.name) (\($0.count))" }.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
    }

    var summary: String {
        let verb = sessions.count == 1 ? "is" : "are"
        return paused ? "\(names) \(verb) paused — you have control" : "\(names) \(verb) controlling this tab"
    }
}

/// A live connection request currently waiting for user approval in Hop.
struct PendingAgentApproval: Identifiable, Equatable, Sendable {
    let id: UUID
    let targetWindowID: UUID
    let peerDisplayName: String
    let requestedClientLabel: String?
    let ancestrySummary: String
    /// Safest initial scope pre-selected in the consent sheet (never escalated by the requester).
    let initialScope: AgentLiveScope
    /// Scope asked for by the requester (shown as text if broader than `initialScope`).
    let requestedScope: AgentLiveScope
    let currentSpaceID: UUID
    let currentSpaceName: String
    let requestedSpaceName: String?
    let requestedReadOnly: Bool
    /// Safest initial eval toggle (never auto-enabled unless Hop's default setting allows it).
    let initialAllowEval: Bool
    let requestedAllowEval: Bool
    let requestedAllowFiles: [String]
    let requestedDebug: Bool
    let expiresAt: Date
}

/// In-app live agent server embedded inside Hop (non-private `Library` only).
///
/// Security invariants:
/// - Disabled by default (`AppSettings.agentEnabled == false`); creates no socket until enabled.
/// - Listens exclusively on a user-only `0600` Unix domain socket inside a `0700` directory,
///   with `LOCAL_PEERCRED` UID enforcement.
/// - Every command other than `ping` and `request_session` requires a 256-bit in-memory bearer token
///   minted only after explicit user consent in Hop.
/// - Private windows (`Library.isPrivate` / `Browser.isPrivate`), `Passwords`, and `Passkeys` are
///   never enumerated or exposed.
/// - Normal browsing tabs run zero agent scripts; `.page`-world debug capture is strictly opt-in
///   per agent-controlled tab and cleaned up immediately on `debug off` or session stop.
@Observable
@MainActor
final class LiveAgentServer {
    static let maxActiveSessions = 8
    static let agentSpaceSource = "hop:agent"

    let socketURL: URL
    private(set) var isRunning = false
    private(set) var lastError: String?
    private(set) var sessions: [LiveSessionRecord] = []
    /// Window-scoped tabs explicitly controlled by active sessions (mapped to every session that used them, oldest first).
    private(set) var controlledTabs: [LiveTabKey: [UUID]] = [:]
    /// Agents that left while you had them paused, by the tabs that were yours
    /// then. Those stay yours until you press Resume or Stop on one of them.
    private var departed: [LiveTabKey: [LiveSessionRecord]] = [:]
    /// Spaces wholly owned by active `.agentSpace` sessions (space ID → session IDs, oldest first).
    private(set) var agentSpaceSessions: [UUID: [UUID]] = [:]
    /// Pending consent request awaiting user approval in a non-private main window.
    var pendingApproval: PendingAgentApproval?

    @ObservationIgnored weak var library: Library?
    @ObservationIgnored var approvalTimeoutSeconds: TimeInterval = 60
    @ObservationIgnored var pauseWaitTimeoutSeconds: TimeInterval = 25
    @ObservationIgnored var approvalRejectCooldownSeconds: TimeInterval = 5
    /// Idle expiry for live sessions (default 30 min; 0 disables) so abandoned CLI sessions
    /// don't pile up against `maxActiveSessions`.
    @ObservationIgnored var sessionIdleTimeoutSeconds: TimeInterval = 30 * 60
    /// Optional automated approval hook used exclusively by tests (nil in production UI).
    @ObservationIgnored var approvalHandler: ((PendingAgentApproval) async -> AgentApprovalDecision)?

    @ObservationIgnored private let driver = AgentPageDriver()
    @ObservationIgnored private var socketServer: AgentSocketServer?
    @ObservationIgnored private var idleSweepTask: Task<Void, Never>?
    @ObservationIgnored private var activeSessions: [UUID: LiveSessionState] = [:]

    @ObservationIgnored private var pendingContinuation: CheckedContinuation<PendingApprovalOutcome, Never>?
    @ObservationIgnored private var pendingTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var lastApprovalRejectedAt: Date?

    @ObservationIgnored private var navWaiters: [LiveTabKey: LiveNavWaiter] = [:]
    @ObservationIgnored private var lastHTTPStatusByTab: [LiveTabKey: Int] = [:]
    @ObservationIgnored private var lastPolicyErrorByTab: [LiveTabKey: AgentError] = [:]
    @ObservationIgnored private var pendingUploadsByTab: [LiveTabKey: PendingUpload] = [:]

    private enum PendingApprovalOutcome {
        case decided(AgentApprovalDecision)
        case timedOut
        case cancelled
    }

    private enum PauseWaitResult {
        case resumed
        case timedOut
        case revoked
    }

    private final class PendingUpload {
        let sessionID: UUID
        let urls: [URL]
        var consumed = false
        init(sessionID: UUID, urls: [URL]) {
            self.sessionID = sessionID
            self.urls = urls
        }
    }

    private final class LiveSessionState {
        let id: UUID
        let token: String
        let clientName: String
        let ancestrySummary: String
        let scope: AgentLiveScope
        let allowedSpaceID: UUID?
        let readOnly: Bool
        let allowEval: Bool
        let debugDefault: Bool
        let createdAt: Date
        var lastActivityAt: Date
        var inFlightCommands = 0
        var lastCommandFinishedAt: Date?
        var policy: AgentPolicy
        var paused = false
        /// How often you've paused it, so a command knows when you have since it began.
        var pauses = 0
        var revoked = false
        var activeTabKey: LiveTabKey?
        /// The tab its last command was for. A popup that command opened
        /// becomes `activeTabKey`, and this stays.
        var commandTabKey: LiveTabKey?
        /// The tabs it opened itself, the one it used last at the end: `open`
        /// goes on there, not in one of yours that it only read. One you've
        /// pinned is yours too.
        var ownTabIDs: [UUID] = []
        var touchedTabKeys: Set<LiveTabKey> = []
        var debugTabKeys: Set<LiveTabKey> = []
        var debugDisabledTabKeys: Set<LiveTabKey> = []
        var dialogRule: DialogRule?
        /// It had no tab when it set the rule, nor has it used one since.
        var dialogRuleIsForAnyTab = false
        var dialogHistory: [DialogEvent] = []
        var pauseWaiters: [UUID: (CheckedContinuation<PauseWaitResult, Never>, Task<Void, Never>)] = [:]

        init(
            id: UUID = UUID(),
            token: String,
            clientName: String,
            ancestrySummary: String,
            scope: AgentLiveScope,
            allowedSpaceID: UUID?,
            readOnly: Bool,
            allowEval: Bool,
            debugDefault: Bool,
            policy: AgentPolicy
        ) {
            self.id = id
            self.token = token
            self.clientName = clientName
            self.ancestrySummary = ancestrySummary
            self.scope = scope
            self.allowedSpaceID = allowedSpaceID
            self.readOnly = readOnly
            self.allowEval = allowEval
            self.debugDefault = debugDefault
            self.policy = policy
            self.createdAt = .now
            self.lastActivityAt = .now
        }

        /// Whether what it's doing now can be in this tab.
        func isOn(_ key: LiveTabKey) -> Bool { activeTabKey == key || commandTabKey == key }

        /// Whether it said how to answer a dialog here.
        func hasRule(for key: LiveTabKey) -> Bool { dialogRule != nil && (dialogRuleIsForAnyTab || isOn(key)) }
    }

    private final class LiveNavWaiter {
        let sessionID: UUID
        var navigation: WKNavigation?
        var didCommit = false
        private var continuation: CheckedContinuation<Void, Error>?
        var timeoutTask: Task<Void, Never>?
        private var resumed = false

        var isResolved: Bool { resumed }

        init(sessionID: UUID, navigation: WKNavigation?, continuation: CheckedContinuation<Void, Error>) {
            self.sessionID = sessionID
            self.navigation = navigation
            self.continuation = continuation
        }

        func matches(_ nav: WKNavigation?) -> Bool {
            guard let expected = navigation else { return true }
            guard let nav else { return false }
            return nav === expected
        }

        func resolve(_ result: Result<Void, Error>) {
            guard !resumed else { return }
            resumed = true
            timeoutTask?.cancel()
            timeoutTask = nil
            let cont = continuation
            continuation = nil
            cont?.resume(with: result)
        }
    }

    static func defaultSocketURL() -> URL {
        if let override = ProcessInfo.processInfo.environment["HOP_LIVE_SOCKET"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return Store.folder
            .appendingPathComponent("agent", isDirectory: true)
            .appendingPathComponent("live.sock")
    }

    init(library: Library, socketURL: URL? = nil) {
        self.library = library
        self.socketURL = socketURL ?? Self.defaultSocketURL()
    }

    // MARK: - Lifecycle

    func start() {
        guard let library, !library.isPrivate else { return }
        guard socketServer == nil else { return }
        lastError = nil

        let server = AgentSocketServer(
            socketURL: socketURL,
            handler: { [weak self] request, peer in
                guard let self else {
                    return .failure(id: request.id, error: .unauthorized("Live Hop agent server stopped"))
                }
                return await self.handle(request, peer: peer)
            }
        )
        do {
            try server.start()
            socketServer = server
            isRunning = true
            startIdleSweep()
        } catch let err as AgentError {
            lastError = err.message
            isRunning = false
        } catch {
            lastError = error.localizedDescription
            isRunning = false
        }
    }

    func stop() {
        idleSweepTask?.cancel()
        idleSweepTask = nil
        resolvePendingApproval(.cancelled)
        stopAll()
        for (_, waiter) in navWaiters {
            waiter.resolve(.failure(AgentError.unauthorized("Live Hop agent server stopped")))
        }
        navWaiters.removeAll()
        pendingUploadsByTab.removeAll()
        lastHTTPStatusByTab.removeAll()
        lastPolicyErrorByTab.removeAll()

        socketServer?.stop()
        socketServer = nil
        isRunning = false
    }

    func settingsChanged() {
        guard let library, !library.isPrivate else { return }
        for session in activeSessions.values {
            session.policy.deniedDomains = library.settings.agentDeniedDomains
        }
        syncCaptures()
    }

    // MARK: - User Controls (Consent, Pause/Resume, Stop)

    func approvePending(_ decision: AgentApprovalDecision) {
        resolvePendingApproval(.decided(decision))
    }

    func denyPending() {
        resolvePendingApproval(.decided(.denied))
    }

    private func resolvePendingApproval(_ outcome: PendingApprovalOutcome) {
        pendingTimeoutTask?.cancel()
        pendingTimeoutTask = nil
        pendingApproval = nil
        let cont = pendingContinuation
        pendingContinuation = nil
        cont?.resume(returning: outcome)
    }

    private func startIdleSweep() {
        idleSweepTask?.cancel()
        idleSweepTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self else { return }
                self.sweepIdleSessions()
            }
        }
    }

    func sweepIdleSessions(now: Date = .now) {
        guard sessionIdleTimeoutSeconds > 0 else { return }
        let expired = activeSessions.values.filter { session in
            !session.paused && session.inFlightCommands == 0
                && now.timeIntervalSince(session.lastActivityAt) >= sessionIdleTimeoutSeconds
        }.map(\.id)
        for id in expired {
            stop(sessionID: id)
        }
    }

    func pause(sessionID: UUID) {
        guard let session = activeSessions[sessionID], !session.revoked else { return }
        if !session.paused { session.pauses += 1 }
        session.paused = true
        session.lastActivityAt = .now
        // The page still loads, for you, but the agent isn't told how that went.
        endNavigations(of: session, with: .paused("Agent session was paused by the user in Hop"))
        publishState()
    }

    func resume(sessionID: UUID) {
        guard let session = activeSessions[sessionID], !session.revoked else { return }
        session.paused = false
        for key in departed.keys where session.touchedTabKeys.contains(key) {
            if let tab = findTab(for: key), session.allowedSpaceID ?? tab.spaceID == tab.spaceID { letAgentIn(on: tab, at: key) }
        }
        session.lastActivityAt = .now
        let waiters = session.pauseWaiters
        session.pauseWaiters.removeAll()
        for (_, entry) in waiters {
            entry.1.cancel()
            entry.0.resume(returning: .resumed)
        }
        publishState()
    }

    #if DEBUG
    func pauseWaiterCount(for sessionID: UUID) -> Int {
        activeSessions[sessionID]?.pauseWaiters.count ?? 0
    }

    func runningCommandCount(for sessionID: UUID) -> Int {
        activeSessions[sessionID]?.inFlightCommands ?? 0
    }

    /// Called each time a running `wait` checks its tab is still allowed.
    var onWaitCheckForTesting: (() -> Void)?
    /// Called as each press of a trusted click is about to land.
    var onTrustedPressForTesting: (() -> Void)?
    #endif

    func stop(sessionID: UUID) {
        guard let session = activeSessions.removeValue(forKey: sessionID) else { return }
        teardownSession(session)
        publishState()
    }

    func stopAll() {
        let all = Array(activeSessions.values)
        activeSessions.removeAll()
        departed.removeAll()
        for session in all {
            teardownSession(session)
        }
        publishState()
    }

    private func teardownSession(_ session: LiveSessionState) {
        session.revoked = true

        // Wake any paused RPC waiters immediately with revocation.
        let waiters = session.pauseWaiters
        session.pauseWaiters.removeAll()
        for (_, entry) in waiters {
            entry.1.cancel()
            entry.0.resume(returning: .revoked)
        }

        // Cancel any in-flight navigations and pending file uploads owned by this session.
        endNavigations(of: session, with: .unauthorized("Live agent session was stopped by the user in Hop"))
        let uploadKeys = pendingUploadsByTab.filter { $0.value.sessionID == session.id }.map(\.key)
        for key in uploadKeys {
            pendingUploadsByTab.removeValue(forKey: key)
        }

        // Remove opt-in debug observer scripts AND unhook currently loaded pages cleanly.
        for key in session.debugTabKeys {
            let stillDebugged = activeSessions.values.contains { $0.debugTabKeys.contains(key) }
            if !stillDebugged, let tab = findTab(for: key), let webView = tab.webView {
                Blocker.shared.setAgentScripts([], on: webView.configuration.userContentController)
                Task { @MainActor [weak webView] in
                    guard let webView else { return }
                    await AgentPageDriver.disableDebugObserverNow(on: webView)
                    await AgentPageDriver.disableWebMCPShimNow(on: webView)
                }
            }
        }
    }

    /// Ends the session's waits for a page to load.
    private func endNavigations(of session: LiveSessionState, with error: AgentError) {
        for (key, waiter) in navWaiters where waiter.sessionID == session.id {
            navWaiters.removeValue(forKey: key)
            waiter.resolve(.failure(error))
        }
    }

    private func publishState() {
        let main = primaryNonPrivateBrowser()
        var records: [LiveSessionRecord] = []
        var tabMap: [LiveTabKey: [UUID]] = [:]
        var spaceMap: [UUID: [UUID]] = [:]

        for session in activeSessions.values.sorted(by: { $0.createdAt < $1.createdAt }) {
            let spaceName = session.allowedSpaceID.flatMap { main?.space($0)?.name }
            records.append(LiveSessionRecord(
                id: session.id,
                clientName: session.clientName,
                ancestrySummary: session.ancestrySummary,
                scope: session.scope,
                spaceID: session.allowedSpaceID,
                spaceName: spaceName,
                readOnly: session.readOnly,
                allowEval: session.allowEval,
                debug: session.debugDefault,
                paused: session.paused,
                createdAt: session.createdAt
            ))
            // One you moved out of the session's space is left out where this is read, as it may come back.
            for key in session.touchedTabKeys { tabMap[key, default: []].append(session.id) }
            if session.scope == .agentSpace, let spaceID = session.allowedSpaceID {
                spaceMap[spaceID, default: []].append(session.id)
            }
        }

        sessions = records
        controlledTabs = tabMap
        agentSpaceSessions = spaceMap
        syncCaptures()
        // An offer already up when an agent takes the tab goes.
        for browser in nonPrivateBrowsers() {
            guard let page = browser.fillTarget?.webView,
                  let tab = browser.allPages.first(where: { $0.webView === page }) else { continue }
            if isTabControlled(tab, in: browser) { browser.dropFillOffer(for: tab) }
        }
    }

    // MARK: - Tab Ownership & UI Queries

    /// The agents on the tab, for what Hop shows about it.
    func agents(on tab: BrowserTab, in browser: Browser) -> TabAgents? {
        let ids = controllingSessionIDs(for: tab, in: browser)
        return TabAgents(departedAgents(on: tab, in: browser) + sessions.filter { ids.contains($0.id) })
    }

    func isTabControlled(_ tab: BrowserTab, in browser: Browser) -> Bool {
        !controllingSessionIDs(for: tab, in: browser).isEmpty || !departedAgents(on: tab, in: browser).isEmpty
    }

    private func departedAgents(on tab: BrowserTab, in browser: Browser) -> [LiveSessionRecord] {
        guard !browser.isPrivate else { return [] }
        return (departed[LiveTabKey(windowID: browser.windowID, tabID: tab.id)] ?? []).filter { $0.spaceID.map { $0 == tab.spaceID } ?? true }
    }

    /// The sessions on a tab, oldest first: every one that has used it, or
    /// for one no agent has used yet in the Agent space, every one with that
    /// space.
    private func controllingSessionIDs(for tab: BrowserTab, in browser: Browser) -> [UUID] {
        guard !browser.isPrivate else { return [] }
        let key = LiveTabKey(windowID: browser.windowID, tabID: tab.id)
        let used = (controlledTabs[key] ?? []).filter { id in
            guard let state = activeSessions[id], !state.revoked else { return false }
            // If the user moved a touched tab out of a single-space session's Space, drop control immediately.
            return state.allowedSpaceID.map { $0 == tab.spaceID } ?? true
        }
        if !used.isEmpty || !departedAgents(on: tab, in: browser).isEmpty { return used }
        return (agentSpaceSessions[tab.spaceID] ?? []).filter { activeSessions[$0]?.revoked == false }
    }

    private func controllingStates(for tab: BrowserTab, in browser: Browser) -> [LiveSessionState] {
        controllingSessionIDs(for: tab, in: browser).compactMap { activeSessions[$0] }
    }

    /// The ones that aren't paused, the likeliest to be behind what the page
    /// is doing now first: one with a command running here, then one that
    /// ran a command here last.
    private func workingStates(for tab: BrowserTab, in browser: Browser) -> [LiveSessionState] {
        let key = LiveTabKey(windowID: browser.windowID, tabID: tab.id)
        func rank(_ session: LiveSessionState) -> (Int, Date) {
            (session.isOn(key) && session.inFlightCommands > 0 ? 1 : 0, session.isOn(key) ? session.lastActivityAt : .distantPast)
        }
        return controllingStates(for: tab, in: browser).filter { !$0.paused }.sorted { rank($0) > rank($1) }
    }

    /// Whether you've taken the tab back: agents were on it, and every one is
    /// paused, or left while it was. `session`: from any other than this.
    private func isYours(_ tab: BrowserTab, in browser: Browser, from session: LiveSessionState? = nil) -> Bool {
        let agents = controllingStates(for: tab, in: browser)
        return agents.allSatisfy(\.paused) && !agents.contains { $0 === session }
            && !(agents.isEmpty && departedAgents(on: tab, in: browser).isEmpty)
    }

    /// Console and network capture, and page tools, are on where an agent that
    /// has them is at work: not in a tab you've taken back, one out of its
    /// reach, or on a page it's blocked from. The only place that switches them
    /// on or off. Asked again whenever that may have changed, and as each page
    /// comes up, since Back brings one as it was when you left it.
    private func syncCapture(on tab: BrowserTab, in browser: Browser) {
        let key = LiveTabKey(windowID: browser.windowID, tabID: tab.id)
        guard let webView = tab.webView, activeSessions.values.contains(where: { $0.debugTabKeys.contains(key) }) else { return }
        let on = workingStates(for: tab, in: browser).contains { $0.debugTabKeys.contains(key) && !isBlockedByPolicy(tab, session: $0) }
        Blocker.shared.setAgentScripts(on ? Self.captureScripts : [], on: webView.configuration.userContentController)
        AgentPageDriver.capture(on, on: webView)
    }

    private static let captureScripts = [AgentPageDriver.makeDebugObserverUserScript(), AgentPageDriver.makeWebMCPShimUserScript()]

    private func syncCaptures() {
        for key in Set(activeSessions.values.flatMap(\.debugTabKeys)) {
            if let browser = nonPrivateBrowsers().first(where: { $0.windowID == key.windowID }), let tab = browser.tabs[key.tabID] {
                syncCapture(on: tab, in: browser)
            }
        }
    }

    /// A tab that slept lost what captured its page. Back before it loads.
    func tabWoke(_ tab: BrowserTab, in browser: Browser) { syncCapture(on: tab, in: browser) }

    /// Whether a tab on screen in the window, in any pane of a split, is one
    /// you've taken back. Another agent then can't show a different one there,
    /// which would take what you're typing along with it.
    private func isViewHeld(in browser: Browser, from session: LiveSessionState? = nil) -> Bool {
        browser.shownTabs(in: browser.currentSpace).contains { id in
            browser.tabs[id].map { isYours($0, in: browser, from: session) } ?? false
        }
    }

    /// Whether the session is kept off the tab until you press Resume or Stop:
    /// it's yours, or on screen beside one that is, where a question the page
    /// asks (a file, a password) would come over yours.
    private func isHeld(_ tab: BrowserTab, in browser: Browser, from session: LiveSessionState) -> Bool {
        isYours(tab, in: browser, from: session)
            || browser.shownTabs(in: browser.currentSpace).contains(tab.id) && isViewHeld(in: browser, from: session)
    }

    /// Whether what an agent does in `tab` could come up over a tab that's
    /// yours. Not from a tab on screen beside it: agents are kept off that
    /// one too (see `isHeld`), so what happens there is your doing.
    func couldCoverYours(_ tab: BrowserTab, in browser: Browser) -> Bool {
        // A panel for a tab out of sight goes on the window in front.
        !workingStates(for: tab, in: browser).isEmpty && !browser.shownTabs(in: browser.currentSpace).contains(tab.id)
            && [browser, targetNonPrivateBrowser()].contains { $0.map { isViewHeld(in: $0) } ?? false }
    }

    /// "Pause for me" on a tab: every agent on it, not only the one that came last.
    func pauseAgents(on tab: BrowserTab, in browser: Browser) {
        for id in controllingSessionIDs(for: tab, in: browser) { pause(sessionID: id) }
    }

    func resumeAgents(on tab: BrowserTab, in browser: Browser) {
        let agents = agents(on: tab, in: browser)?.sessions ?? []
        forget(agents)
        for session in agents { resume(sessionID: session.id) }
    }

    func stopAgents(on tab: BrowserTab, in browser: Browser) {
        let agents = agents(on: tab, in: browser)?.sessions ?? []
        forget(agents)
        for session in agents { stop(sessionID: session.id) }
    }

    /// With an agent at work on it the tab isn't yours alone any more, so those
    /// that left it are forgotten, but for any whose space it has moved out of.
    private func letAgentIn(on tab: BrowserTab, at key: LiveTabKey) {
        guard let left = departed[key] else { return }
        let elsewhere = left.filter { $0.spaceID ?? tab.spaceID != tab.spaceID }
        departed[key] = elsewhere.isEmpty ? nil : elsewhere
    }

    /// Lets go of the tabs held for agents that left.
    private func forget(_ agents: [LiveSessionRecord]) {
        let ids = Set(agents.map(\.id))
        departed = departed.mapValues { $0.filter { !ids.contains($0.id) } }.filter { !$0.value.isEmpty }
    }

    /// Suppresses Hop's password fill/save bar on any tab controlled by an active agent session.
    /// Kept suppressed even while paused (until Resume or Stop frees the tab, if the agent left) because resuming hands the DOM back to the agent.
    func shouldSuppressPasswordUI(for tab: BrowserTab, in browser: Browser) -> Bool {
        isTabControlled(tab, in: browser)
    }

    /// Blocks WebAuthn / Passkey prompts on any tab controlled by an active agent session.
    func shouldSuppressPasskeys(for tab: BrowserTab, in browser: Browser) -> Bool {
        isTabControlled(tab, in: browser)
    }

    /// Suppresses pinned-tab Peek redirection and external-app link sheets while an unpaused agent drives the tab.
    func shouldSuppressPinPeek(for tab: BrowserTab, in browser: Browser) -> Bool {
        !workingStates(for: tab, in: browser).isEmpty
    }

    // MARK: - TabController & Window Hooks

    /// Enforces agent navigation policy when an unpaused agent controls `tab`.
    /// Returns `nil` for normal user tabs or paused sessions so Hop's default policy runs untouched.
    /// `isDownload`: a link that saves what it points to (`download`), which
    /// asks that address for it all the same.
    func policyForNavigation(url: URL, isMainFrame: Bool, isDownload: Bool = false,
                             tab: BrowserTab, in browser: Browser) -> Result<Void, AgentError>? {
        let working = workingStates(for: tab, in: browser)
        guard !working.isEmpty else { return nil }
        let scheme = (url.scheme ?? "").lowercased()
        if !isMainFrame, scheme == "about" || scheme == "blob" {
            return .success(())
        }
        // A file the page made itself (an export saved from a blob: or data:
        // link) asks no site for anything.
        if isDownload, scheme == "blob" || scheme == "data" {
            return .success(())
        }
        let key = LiveTabKey(windowID: browser.windowID, tabID: tab.id)
        let verdict = verdict(on: url, for: controllingStates(for: tab, in: browser))
        if case .failure(let err) = verdict, isMainFrame, navWaiters[key] != nil {
            lastPolicyErrorByTab[key] = err
        }
        return verdict
    }

    /// Whether something in a tab may go to `url` with these agents on it:
    /// only if each of them may. Blocked Domains are the same for all, but
    /// folders you approved aren't, and what one opens there another could see.
    private func verdict(on url: URL, for agents: [LiveSessionState]) -> Result<Void, AgentError> {
        let refusals = agents.map { $0.policy.validateNavigation(url) }.filter { if case .failure = $0 { true } else { false } }
        guard let refusal = refusals.first else { return .success(()) }
        return refusals.count == agents.count ? refusal
            : .failure(.policyBlocked("Another agent that used this tab isn't approved for '\(url.absoluteString)'; open it in a new tab"))
    }

    /// Validates whether an unpaused agent-controlled tab may open a popup to `url`.
    func allowPopup(url: URL?, opener: BrowserTab, in browser: Browser) -> Bool {
        let working = workingStates(for: opener, in: browser)
        guard !working.isEmpty, let url else { return true }
        if case .failure = verdict(on: url, for: controllingStates(for: opener, in: browser)) {
            return false
        }
        return true
    }

    /// Inherits agent tracking and opt-in debug observer onto popups opened by an agent-controlled tab.
    func didAdoptPopup(_ popupTab: BrowserTab, opener: BrowserTab, in browser: Browser) {
        let agents = controllingStates(for: opener, in: browser), gone = departedAgents(on: opener, in: browser)
        guard !agents.isEmpty || !gone.isEmpty else { return }
        let openerKey = LiveTabKey(windowID: browser.windowID, tabID: opener.id)
        let popupKey = LiveTabKey(windowID: browser.windowID, tabID: popupTab.id)
        if !gone.isEmpty { departed[popupKey] = gone }
        popupTab.usedByAgent = true
        // Whose commands go to the popup from now on: only the one that opened it.
        (workingStates(for: opener, in: browser).first ?? agents.last)?.activeTabKey = popupKey
        for session in agents {
            session.touchedTabKeys.insert(popupKey)
            if session.debugDefault || session.debugTabKeys.contains(openerKey) { session.debugTabKeys.insert(popupKey) }
        }
        publishState()
    }

    func didReceiveHTTPStatus(_ status: Int, tab: BrowserTab, in browser: Browser) {
        lastHTTPStatusByTab[LiveTabKey(windowID: browser.windowID, tabID: tab.id)] = status
    }

    func didCommitNavigation(tab: BrowserTab, in browser: Browser, navigation: WKNavigation?) {
        let key = LiveTabKey(windowID: browser.windowID, tabID: tab.id)
        if let waiter = navWaiters[key], waiter.matches(navigation) {
            waiter.didCommit = true
        }
        syncCapture(on: tab, in: browser)
    }

    func didFinishNavigation(tab: BrowserTab, in browser: Browser, navigation: WKNavigation?) {
        let key = LiveTabKey(windowID: browser.windowID, tabID: tab.id)
        if let waiter = navWaiters[key], waiter.matches(navigation) {
            navWaiters.removeValue(forKey: key)
            waiter.resolve(.success(()))
        }
    }

    func didFailNavigation(tab: BrowserTab, in browser: Browser, navigation: WKNavigation?, error: Error, isProvisional: Bool = true) {
        let key = LiveTabKey(windowID: browser.windowID, tabID: tab.id)
        let nsError = error as NSError
        if let policyErr = lastPolicyErrorByTab.removeValue(forKey: key),
           let waiter = navWaiters[key], waiter.matches(navigation) {
            navWaiters.removeValue(forKey: key)
            waiter.resolve(.failure(policyErr))
            return
        }
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            if let waiter = navWaiters[key], waiter.matches(navigation) {
                navWaiters.removeValue(forKey: key)
                if !isProvisional && waiter.didCommit {
                    // WebKit can report post-commit NSURLErrorCancelled (-999) without calling
                    // didFinish on bfcache restores (e.g. goBack/goForward). The page already committed.
                    waiter.resolve(.success(()))
                } else {
                    waiter.resolve(.failure(AgentError.navigationFailed("Navigation cancelled")))
                }
            }
            return
        }
        if let waiter = navWaiters[key], waiter.matches(navigation) {
            navWaiters.removeValue(forKey: key)
            waiter.resolve(.failure(AgentError.navigationFailed(error.localizedDescription)))
        }
    }

    /// A page asks before it's left. If an agent's command is taking it
    /// elsewhere, in one of your spaces, that fails and the page stays. (Once
    /// the agent's own page is there, it's not the agent leaving that.)
    func pageAsks(_ tab: BrowserTab, in browser: Browser) -> Bool {
        let key = LiveTabKey(windowID: browser.windowID, tabID: tab.id)
        guard let waiter = navWaiters[key], !waiter.didCommit, activeSessions[waiter.sessionID]?.scope != .agentSpace else { return false }
        navWaiters.removeValue(forKey: key)
        waiter.resolve(.failure(Self.pageStayed))
        return true
    }

    private static let pageStayed = AgentError.navigationFailed(
        "The page stays: it asks before it's left or closed, as something may not be saved, or it didn't answer. Use a new tab, or ask the user to close it.")

    /// Handles JS alert/confirm/prompt/beforeunload without blocking Hop when an unpaused agent drives `tab`.
    /// Returns `nil` when the tab is user-controlled, paused, or (in shared spaces) when no agent
    /// command is actively running and no dialog rule was armed — preventing silent draft loss on user tabs.
    /// Leaving a page in shared spaces is never an agent's to answer.
    func handleDialog(kind: String, message: String, defaultText: String?, tab: BrowserTab, in browser: Browser) -> (accepted: Bool, text: String?)? {
        // A page on a blocked domain keeps its dialogs to you: never answered
        // for you, nor kept where the agent could read them.
        let key = LiveTabKey(windowID: browser.windowID, tabID: tab.id)
        let candidates = workingStates(for: tab, in: browser).filter { session in
            let recentlyActive = session.inFlightCommands > 0
                || (session.lastCommandFinishedAt.map { Date().timeIntervalSince($0) < 0.5 } ?? false)
            // Its work in another tab, or an answer meant for there, doesn't count here.
            return (kind != "beforeunload" || session.scope == .agentSpace) && !isBlockedByPolicy(tab, session: session)
                && (session.scope == .agentSpace || session.hasRule(for: key) || session.isOn(key) && recentlyActive)
        }
        // One that can only read is the last to answer for the others.
        guard let session = candidates.first(where: { !$0.readOnly }) ?? candidates.first else { return nil }
        let rule = session.hasRule(for: key) ? session.dialogRule : nil
        if rule != nil { session.dialogRule = nil }
        let accepted: Bool
        let promptText: String?
        let handledLabel: String
        switch kind {
        case "alert":
            accepted = true
            promptText = nil
            handledLabel = "accepted"
        case "beforeunload":
            accepted = rule?.action != .dismiss
            promptText = nil
            handledLabel = accepted ? "accepted" : "dismissed"
        case "confirm":
            accepted = rule?.action == .accept
            promptText = nil
            handledLabel = accepted ? "accepted" : "dismissed"
        case "prompt":
            if rule?.action == .accept {
                accepted = true
                promptText = rule?.text ?? defaultText ?? ""
                handledLabel = "accepted"
            } else {
                accepted = false
                promptText = nil
                handledLabel = "dismissed"
            }
        default:
            accepted = false
            promptText = nil
            handledLabel = "dismissed"
        }
        session.dialogHistory.append(DialogEvent(
            ts: Date().timeIntervalSince1970,
            kind: kind,
            message: message,
            defaultText: defaultText,
            handled: handledLabel
        ))
        if session.dialogHistory.count > 100 {
            session.dialogHistory.removeFirst(session.dialogHistory.count - 100)
        }
        return (accepted, promptText)
    }

    func consumePendingUpload(for tab: BrowserTab, in browser: Browser) -> [URL]? {
        let key = LiveTabKey(windowID: browser.windowID, tabID: tab.id)
        guard let pending = pendingUploadsByTab.removeValue(forKey: key) else { return nil }
        pending.consumed = true
        return pending.urls
    }

    func tabClosed(_ tabID: UUID, in windowID: UUID) {
        let key = LiveTabKey(windowID: windowID, tabID: tabID)
        if let waiter = navWaiters.removeValue(forKey: key) {
            waiter.resolve(.failure(AgentError.notFound("Tab was closed during navigation")))
        }
        pendingUploadsByTab.removeValue(forKey: key)
        lastHTTPStatusByTab.removeValue(forKey: key)
        lastPolicyErrorByTab.removeValue(forKey: key)
        departed.removeValue(forKey: key)
        var changed = false
        for session in activeSessions.values {
            if session.touchedTabKeys.remove(key) != nil { changed = true }
            if session.debugTabKeys.remove(key) != nil { changed = true }
            if session.activeTabKey == key { session.activeTabKey = nil }
            if session.commandTabKey == key { session.commandTabKey = nil }
            // Brought back later (⇧⌘T), it's yours.
            session.ownTabIDs.removeAll { $0 == tabID }
        }
        if changed { publishState() }
    }

    /// A tab dragged into a new window keeps its agents, paused or not, and their limits.
    func tabMoved(_ tabID: UUID, from oldWindowID: UUID, to newWindowID: UUID) {
        let old = LiveTabKey(windowID: oldWindowID, tabID: tabID), new = LiveTabKey(windowID: newWindowID, tabID: tabID)
        if let waiter = navWaiters.removeValue(forKey: old) {
            waiter.resolve(.failure(AgentError.navigationFailed("The tab was moved to another window during navigation")))
        }
        pendingUploadsByTab.removeValue(forKey: old)
        lastPolicyErrorByTab.removeValue(forKey: old)
        lastHTTPStatusByTab[new] = lastHTTPStatusByTab.removeValue(forKey: old)
        departed[new] = departed.removeValue(forKey: old)
        for session in activeSessions.values {
            for keys in [\LiveSessionState.touchedTabKeys, \.debugTabKeys, \.debugDisabledTabKeys] where session[keyPath: keys].remove(old) != nil {
                session[keyPath: keys].insert(new)
            }
            if session.activeTabKey == old { session.activeTabKey = new }
            if session.commandTabKey == old { session.commandTabKey = new }
        }
        publishState()
    }

    /// Tabs went to another space, where other agents may reach them.
    func tabsChangedSpace() { publishState() }

    /// `keepingTabs`: the first window's pages stay for when it opens again, and so do the agents on them.
    func windowClosed(_ windowID: UUID, keepingTabs: Bool = false) {
        if pendingApproval?.targetWindowID == windowID {
            resolvePendingApproval(.cancelled)
        }
        if keepingTabs { return }
        let matchingNavs = navWaiters.keys.filter { $0.windowID == windowID }
        for key in matchingNavs {
            if let waiter = navWaiters.removeValue(forKey: key) {
                waiter.resolve(.failure(AgentError.notFound("Window closed during navigation")))
            }
        }
        pendingUploadsByTab = pendingUploadsByTab.filter { $0.key.windowID != windowID }
        lastHTTPStatusByTab = lastHTTPStatusByTab.filter { $0.key.windowID != windowID }
        lastPolicyErrorByTab = lastPolicyErrorByTab.filter { $0.key.windowID != windowID }
        departed = departed.filter { $0.key.windowID != windowID }
        var changed = false
        for session in activeSessions.values {
            let beforeTouched = session.touchedTabKeys.count
            session.touchedTabKeys = session.touchedTabKeys.filter { $0.windowID != windowID }
            if session.touchedTabKeys.count != beforeTouched { changed = true }
            session.debugTabKeys = session.debugTabKeys.filter { $0.windowID != windowID }
            if session.activeTabKey?.windowID == windowID { session.activeTabKey = nil }
            if session.commandTabKey?.windowID == windowID { session.commandTabKey = nil }
        }
        if changed { publishState() }
    }

    func spaceDeleted(_ spaceID: UUID) {
        departed = departed.mapValues { $0.filter { $0.spaceID != spaceID } }.filter { !$0.value.isEmpty }
        let toStop = activeSessions.values.filter { $0.allowedSpaceID == spaceID }.map(\.id)
        for id in toStop {
            stop(sessionID: id)
        }
    }

    // MARK: - RPC Entrypoint

    func handle(_ request: AgentRequest, peer: PeerIdentity) async -> AgentResponse {
        guard let library, !library.isPrivate, library.settings.agentEnabled else {
            return .failure(id: request.id, error: .unauthorized("Live Hop agent control is disabled"))
        }

        let params = request.params ?? [:]

        // Unauthenticated methods: minimal ping + interactive consent handshake.
        if request.method == "ping" {
            return .success(id: request.id, result: .object([
                "ok": .bool(true),
                "mode": .string("live"),
                "protocolVersion": .int(hopAgentProtocolVersion),
                "enabled": .bool(true),
                "requiresAuth": .bool(true),
            ]))
        }

        if request.method == "request_session" {
            do {
                let result = try await handleRequestSession(params: params, peer: peer)
                return .success(id: request.id, result: result)
            } catch let err as AgentError {
                return .failure(id: request.id, error: err)
            } catch {
                return .failure(id: request.id, error: .internalError(error.localizedDescription))
            }
        }

        // All other methods require a valid in-memory session token.
        sweepIdleSessions()
        guard let session = authenticate(token: request.token) else {
            return .failure(id: request.id, error: .unauthorized("Missing or invalid live session token. Run 'hop connect --live' first."))
        }
        session.lastActivityAt = .now

        if request.method == "disconnect" {
            // Leaving while paused doesn't hand the tab you're using to the next agent.
            if session.paused, let record = sessions.first(where: { $0.id == session.id }) {
                for browser in nonPrivateBrowsers() {
                    for tab in browser.tabs.values where isYours(tab, in: browser) {
                        let key = LiveTabKey(windowID: browser.windowID, tabID: tab.id)
                        let agents = controllingStates(for: tab, in: browser)
                        guard agents.contains(where: { $0 === session }) else { continue }
                        departed[key, default: []].append(record)
                        // Those paused with it stay on the tab, one in the Agent space that none had used included.
                        for agent in agents where agent !== session { agent.touchedTabKeys.insert(key) }
                    }
                }
            }
            stop(sessionID: session.id)
            return .success(id: request.id, result: .object(["disconnected": .bool(true)]))
        }

        if request.method == "status" {
            return handleStatus(requestID: request.id, session: session)
        }

        session.inFlightCommands += 1
        defer {
            session.inFlightCommands = max(0, session.inFlightCommands - 1)
            session.lastCommandFinishedAt = .now
            session.lastActivityAt = .now
        }

        do {
            // Wait if user paused this session (takeover for 2FA/CAPTCHA/sign-in).
            try await waitIfPaused(session: session, params: params)

            // Enforce read-only sessions before touching any browser state.
            if session.readOnly, isMutatingMethod(request.method, params: params) {
                throw AgentError.readOnly("Session was approved as read-only; '\(request.method)' is not permitted")
            }

            // Stopped or paused while it ran, it gives back nothing, an error from the page included.
            let uninterrupted = uninterrupted(session)
            let result: JSONValue
            do {
                result = try await dispatch(method: request.method, params: params, session: session)
            } catch {
                try uninterrupted()
                throw error
            }
            try uninterrupted()
            return .success(id: request.id, result: result)
        } catch let err as AgentError {
            return .failure(id: request.id, error: err)
        } catch {
            return .failure(id: request.id, error: .internalError(error.localizedDescription))
        }
    }

    private func authenticate(token: String?) -> LiveSessionState? {
        guard let token, !token.isEmpty else { return nil }
        for session in activeSessions.values where !session.revoked {
            if AgentToken.constantTimeEquals(session.token, token) {
                return session
            }
        }
        return nil
    }

    private func isMutatingMethod(_ method: String, params: [String: JSONValue]) -> Bool {
        switch method {
        case "ping", "status", "disconnect", "tabs", "spaces", "show", "snapshot", "text", "screenshot", "wait", "list_tools":
            return false
        case "pdf":
            return (params["mode"]?.stringValue?.lowercased() ?? "text") == "save"
        case "console", "network":
            return params["clear"]?.boolValue == true
        case "dialog":
            return params["action"]?.stringValue != nil || params["clear"]?.boolValue == true
        case "debug":
            return params["status"]?.boolValue != true
        case "cookies":
            return (params["action"]?.stringValue?.lowercased() ?? "list") != "list"
        default:
            return true
        }
    }

    private func waitIfPaused(session: LiveSessionState, params: [String: JSONValue]) async throws {
        while session.paused && !session.revoked {
            let requested = params["timeout"]?.doubleValue ?? pauseWaitTimeoutSeconds
            let waitSecs = max(0.1, min(pauseWaitTimeoutSeconds, requested))
            let waiterID = UUID()
            let outcome: PauseWaitResult = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let timeoutTask = Task { @MainActor [weak session] in
                        try? await Task.sleep(for: .milliseconds(Int(waitSecs * 1000)))
                        guard let session, let entry = session.pauseWaiters.removeValue(forKey: waiterID) else { return }
                        entry.0.resume(returning: .timedOut)
                    }
                    session.pauseWaiters[waiterID] = (continuation, timeoutTask)
                }
            } onCancel: {
                Task { @MainActor [weak session] in
                    guard let session, let entry = session.pauseWaiters.removeValue(forKey: waiterID) else { return }
                    entry.1.cancel()
                    entry.0.resume(returning: .timedOut)
                }
            }

            switch outcome {
            case .resumed:
                continue
            case .revoked:
                throw AgentError.unauthorized("Live agent session was stopped by the user in Hop")
            case .timedOut:
                throw AgentError.paused("Agent session is paused by the user in Hop; wait for the user to click Resume and retry")
            }
        }
        if session.revoked {
            throw AgentError.unauthorized("Live agent session was stopped by the user in Hop")
        }
    }

    // MARK: - Consent Handshake

    private func handleRequestSession(params: [String: JSONValue], peer: PeerIdentity) async throws -> JSONValue {
        sweepIdleSessions()
        guard let library, !library.isPrivate else {
            throw AgentError.internalError("No non-private Hop window is available")
        }
        guard activeSessions.count < Self.maxActiveSessions else {
            throw AgentError.policyBlocked("Maximum active live agent sessions (\(Self.maxActiveSessions)) reached; stop an existing session in Hop Settings → Agents")
        }
        guard pendingApproval == nil else {
            throw AgentError.policyBlocked("Another agent connection request is already awaiting approval in Hop")
        }
        if let lastRejected = lastApprovalRejectedAt, approvalRejectCooldownSeconds > 0 {
            let elapsed = Date().timeIntervalSince(lastRejected)
            if elapsed < approvalRejectCooldownSeconds {
                let wait = Int(ceil(approvalRejectCooldownSeconds - elapsed))
                throw AgentError.policyBlocked("A recent connection request was rejected or timed out; wait \(wait)s before trying again")
            }
        }

        guard let browser = consentTargetBrowser() else {
            throw AgentError.policyBlocked("Hop currently has an open dialog or no available non-private window; close open sheets and try again")
        }

        let requestedScope = params["scope"]?.stringValue.flatMap(AgentLiveScope.parseCLI)
            ?? library.settings.agentDefaultScope
        let requestedSpaceName = params["spaceName"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedReadOnly = params["readOnly"]?.boolValue ?? false
        let requestedAllowEval = params["allowEval"]?.boolValue ?? library.settings.agentAllowEval
        let requestedDebug = params["debug"]?.boolValue ?? false
        let requestedClientLabel = params["clientName"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

        // Require absolute paths for `--allow-file` (never resolve relative paths against Hop's `/`).
        var requestedAllowFiles: [String] = []
        for raw in (params["allowFiles"]?.arrayValue ?? []).compactMap(\.stringValue) {
            let expanded = (raw as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/") else {
                throw AgentError.invalidParams("--allow-file path '\(raw)' must be an absolute path")
            }
            requestedAllowFiles.append(URL(fileURLWithPath: expanded).standardizedFileURL.path)
        }

        // Pre-select the SAFEST initial scope/eval settings in the consent sheet so a requester
        // can never pre-escalate beyond Hop's configured defaults without explicit user clicks.
        let defaultScopeRank = scopeRank(library.settings.agentDefaultScope)
        let initialScope = scopeRank(requestedScope) <= defaultScopeRank ? requestedScope : library.settings.agentDefaultScope
        let initialAllowEval = library.settings.agentAllowEval && requestedAllowEval && !requestedReadOnly

        let resolvedCurrentSpace: Space
        if requestedScope == .currentSpace, let named = requestedSpaceName, !named.isEmpty,
           let matched = findSpace(namedOrID: named, in: browser.spaces) {
            resolvedCurrentSpace = matched
        } else {
            resolvedCurrentSpace = browser.currentSpace
        }

        let baseTimeout = max(0.2, approvalTimeoutSeconds)
        let timeoutSecs: TimeInterval
        if let requested = params["timeout"]?.doubleValue, requested.isFinite {
            timeoutSecs = max(5.0, min(180.0, requested))
        } else {
            timeoutSecs = baseTimeout
        }
        let approval = PendingAgentApproval(
            id: UUID(),
            targetWindowID: browser.windowID,
            peerDisplayName: peer.displayName,
            requestedClientLabel: (requestedClientLabel?.isEmpty == false) ? requestedClientLabel : nil,
            ancestrySummary: peer.ancestrySummary,
            initialScope: initialScope,
            requestedScope: requestedScope,
            currentSpaceID: resolvedCurrentSpace.id,
            currentSpaceName: resolvedCurrentSpace.name,
            requestedSpaceName: (requestedSpaceName?.isEmpty == false) ? requestedSpaceName : nil,
            requestedReadOnly: requestedReadOnly,
            initialAllowEval: initialAllowEval,
            requestedAllowEval: requestedAllowEval,
            requestedAllowFiles: requestedAllowFiles,
            requestedDebug: requestedDebug,
            expiresAt: Date().addingTimeInterval(timeoutSecs)
        )

        let outcome: PendingApprovalOutcome
        if let approvalHandler {
            outcome = .decided(await approvalHandler(approval))
        } else {
            // Gently notify the user via Dock bounce without stealing keyboard focus from their active app.
            if !Store.isScratch {
                NSApp.requestUserAttention(.informationalRequest)
            }
            outcome = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    self.pendingApproval = approval
                    self.pendingContinuation = continuation
                    self.pendingTimeoutTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(Int(timeoutSecs * 1000)))
                        guard let self, self.pendingApproval?.id == approval.id else { return }
                        self.resolvePendingApproval(.timedOut)
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    guard let self, self.pendingApproval?.id == approval.id else { return }
                    self.resolvePendingApproval(.cancelled)
                }
            }
        }

        if Task.isCancelled {
            lastApprovalRejectedAt = .now
            throw AgentError.denied("Connection request was cancelled by client")
        }

        let decision: AgentApprovalDecision
        switch outcome {
        case .decided(let d) where d.approved:
            lastApprovalRejectedAt = nil
            decision = d
        case .decided:
            lastApprovalRejectedAt = .now
            throw AgentError.denied("Connection request was denied in Hop")
        case .timedOut:
            lastApprovalRejectedAt = .now
            throw AgentError.timeout("Timed out waiting for connection approval in Hop")
        case .cancelled:
            lastApprovalRejectedAt = .now
            throw AgentError.denied("Connection request was cancelled")
        }

        // Re-check enabled state after awaiting user approval.
        guard library.settings.agentEnabled, !library.isPrivate else {
            throw AgentError.unauthorized("Live Hop agent control was turned off")
        }

        let effectiveAllowEval = decision.readOnly ? false : decision.allowEval
        let allowedSpaceID: UUID?
        let spaceName: String?
        switch decision.scope {
        case .agentSpace:
            let space = ensureAgentSpace(in: browser)
            allowedSpaceID = space.id
            spaceName = space.name
        case .currentSpace:
            if let space = browser.space(approval.currentSpaceID) {
                allowedSpaceID = space.id
                spaceName = space.name
            } else {
                allowedSpaceID = browser.currentSpace.id
                spaceName = browser.currentSpace.name
            }
        case .allSpaces:
            allowedSpaceID = nil
            spaceName = nil
        }

        let approvedFiles = decision.allowFiles ? approval.requestedAllowFiles : []
        let policy = AgentPolicy.liveDefault(
            allowEval: effectiveAllowEval,
            deniedDomains: library.settings.agentDeniedDomains,
            allowedFileRoots: approvedFiles
        )

        let token = AgentToken.generate()
        let session = LiveSessionState(
            token: token,
            clientName: approval.peerDisplayName,
            ancestrySummary: approval.ancestrySummary,
            scope: decision.scope,
            allowedSpaceID: allowedSpaceID,
            readOnly: decision.readOnly,
            allowEval: effectiveAllowEval,
            debugDefault: decision.debug,
            policy: policy
        )
        activeSessions[session.id] = session
        publishState()

        return .object([
            "token": .string(token),
            "sessionId": .string(session.id.uuidString),
            "clientName": .string(session.clientName),
            "scope": .string(session.scope.rawValue),
            "spaceId": allowedSpaceID.map { .string($0.uuidString) } ?? .null,
            "spaceName": spaceName.map { .string($0) } ?? .null,
            "readOnly": .bool(session.readOnly),
            "allowEval": .bool(session.allowEval),
            "debug": .bool(session.debugDefault),
        ])
    }

    private func scopeRank(_ scope: AgentLiveScope) -> Int {
        switch scope {
        case .agentSpace: 0
        case .currentSpace: 1
        case .allSpaces: 2
        }
    }

    private func consentTargetBrowser() -> Browser? {
        let browsers = nonPrivateBrowsers()
        guard !browsers.isEmpty else { return nil }
        // In headless unit tests windows are nil; return the target browser directly.
        if browsers.allSatisfy({ $0.window == nil }) {
            return targetNonPrivateBrowser()
        }
        // Prefer frontmost visible, non-minimized non-private window without an open sheet.
        let ordered: [Browser]
        if let front = Browser.front, !front.isPrivate, browsers.contains(where: { $0 === front }) {
            ordered = [front] + browsers.filter { $0 !== front }
        } else {
            ordered = browsers
        }
        if let visible = ordered.first(where: { b in
            guard let w = b.window else { return false }
            return w.isVisible && !w.isMiniaturized && w.attachedSheet == nil
        }) {
            return visible
        }
        return ordered.first { b in
            guard let w = b.window else { return false }
            return w.attachedSheet == nil
        }
    }

    // MARK: - Status

    private func handleStatus(requestID: String, session: LiveSessionState) -> AgentResponse {
        let allowed = allowedTabs(for: session)
        let activeTab = resolveActiveTab(for: session)
        let spaceName = session.allowedSpaceID.flatMap { primaryNonPrivateBrowser()?.space($0)?.name }
        return .success(id: requestID, result: .object([
            "mode": .string("live"),
            "protocolVersion": .int(hopAgentProtocolVersion),
            "sessionId": .string(session.id.uuidString),
            "clientName": .string(session.clientName),
            "scope": .string(session.scope.rawValue),
            "spaceId": session.allowedSpaceID.map { .string($0.uuidString) } ?? .null,
            "spaceName": spaceName.map { .string($0) } ?? .null,
            "readOnly": .bool(session.readOnly),
            "allowEval": .bool(session.allowEval),
            "debug": .bool(session.debugDefault),
            "paused": .bool(session.paused),
            "tabsCount": .int(allowed.count),
            "activeTabId": activeTab.map { .string($0.tab.id.uuidString) } ?? .null,
        ]))
    }

    // MARK: - Command Dispatch

    private func dispatch(method: String, params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        switch method {
        case "spaces":
            return try handleSpaces(session: session)
        case "space":
            return try handleSpaceSwitch(params: params, session: session)
        case "split":
            return try await handleSplit(params: params, session: session)
        case "debug":
            return try await handleDebugToggle(params: params, session: session)
        case "tabs":
            return try handleTabs(session: session)
        case "tab":
            return try handleSelectTab(params: params, session: session)
        case "open":
            return try await handleOpen(params: params, session: session)
        case "goto":
            return try await handleGoto(params: params, session: session)
        case "close":
            return try await handleCloseTab(params: params, session: session)
        case "back":
            return try await handleHistoryNav(params: params, session: session, forward: false)
        case "forward":
            return try await handleHistoryNav(params: params, session: session, forward: true)
        case "reload":
            return try await handleReload(params: params, session: session)
        case "show":
            return try handleShow(params: params, session: session)
        case "snapshot":
            return try await handleSnapshot(params: params, session: session)
        case "text":
            return try await handleText(params: params, session: session)
        case "screenshot":
            return try await handleScreenshot(params: params, session: session)
        case "pdf":
            return try await handlePDF(params: params, session: session)
        case "click":
            return try await handleClick(params: params, session: session)
        case "hover":
            return try await handleHover(params: params, session: session)
        case "fill":
            return try await handleFill(params: params, session: session)
        case "type":
            return try await handleType(params: params, session: session)
        case "press":
            return try await handlePress(params: params, session: session)
        case "select":
            return try await handleSelect(params: params, session: session)
        case "check":
            return try await handleCheck(params: params, session: session)
        case "scroll":
            return try await handleScroll(params: params, session: session)
        case "upload":
            return try await handleUpload(params: params, session: session)
        case "dialog":
            return try handleDialogRPC(params: params, session: session)
        case "wait":
            return try await handleWait(params: params, session: session)
        case "console":
            return try await handleConsole(params: params, session: session)
        case "network":
            return try await handleNetwork(params: params, session: session)
        case "eval":
            return try await handleEval(params: params, session: session)
        case "list_tools":
            return try await handleListTools(params: params, session: session)
        case "call_tool":
            return try await handleCallTool(params: params, session: session)
        case "cookies":
            return try await handleCookies(params: params, session: session)
        case "viewport":
            throw AgentError.invalidParams("Cannot resize the live Hop window via viewport; use a headless session for fixed viewport dimensions")
        default:
            throw AgentError.invalidParams("Unknown method '\(method)'")
        }
    }

    // MARK: - Non-Private Browser / Space / Tab Resolution

    private func nonPrivateBrowsers() -> [Browser] {
        guard let library, !library.isPrivate else { return [] }
        return library.browsers.filter { !$0.isPrivate && !$0.library.isPrivate }
    }

    private func primaryNonPrivateBrowser() -> Browser? {
        nonPrivateBrowsers().first
    }

    private func targetNonPrivateBrowser() -> Browser? {
        let browsers = nonPrivateBrowsers()
        if let front = Browser.front, !front.isPrivate, browsers.contains(where: { $0 === front }) {
            return front
        }
        return browsers.first
    }

    private func findTab(for key: LiveTabKey) -> BrowserTab? {
        guard let browser = nonPrivateBrowsers().first(where: { $0.windowID == key.windowID }) else { return nil }
        return browser.tabs[key.tabID]
    }

    /// Finds or creates Hop's dedicated isolated Agent Space and Agent Profile.
    /// NEVER matches a user-created Space or Profile by name — only matches Hop's tagged
    /// `source == "hop:agent"` Space and `settings.agentProfileID` Profile UUID.
    private func ensureAgentSpace(in browser: Browser) -> Space {
        if let existing = browser.spaces.first(where: { $0.source == Self.agentSpaceSource }) {
            return existing
        }

        let profile: Profile
        if let storedID = browser.settings.agentProfileID,
           let existingProfile = browser.profiles.first(where: { $0.id == storedID }) {
            profile = existingProfile
        } else {
            let profileName = browser.profiles.contains(where: { $0.name == "Agent" }) ? "Hop Agent" : "Agent"
            let created = browser.createProfile(named: profileName)
            browser.settings.agentProfileID = created.id
            profile = created
        }

        let spaceName = browser.spaces.contains(where: { $0.name == "Agent" }) ? "Hop Agent" : "Agent"
        let space = Space(name: spaceName, tint: .purple, profileID: profile.id, source: Self.agentSpaceSource)
        browser.spaces.append(space)
        browser.library.scheduleSave()
        return space
    }

    private func findSpace(namedOrID query: String, in candidates: [Space]) -> Space? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let uuid = UUID(uuidString: trimmed), let exact = candidates.first(where: { $0.id == uuid }) {
            return exact
        }
        let lower = trimmed.lowercased()
        if let exactName = candidates.first(where: { $0.name.lowercased() == lower }) {
            return exactName
        }
        let prefixMatches = candidates.filter { $0.id.uuidString.lowercased().hasPrefix(lower) }
        if prefixMatches.count == 1 { return prefixMatches[0] }
        return nil
    }

    private func allowedSpaces(for session: LiveSessionState) -> [Space] {
        guard let browser = targetNonPrivateBrowser() ?? primaryNonPrivateBrowser() else { return [] }
        if let allowedID = session.allowedSpaceID {
            return browser.space(allowedID).map { [$0] } ?? []
        }
        return browser.spaces
    }

    private struct ResolvedTab {
        let browser: Browser
        let space: Space
        let tab: BrowserTab
        var key: LiveTabKey { LiveTabKey(windowID: browser.windowID, tabID: tab.id) }
    }

    /// Tabs in the session's scope that it may see and use: none on a domain
    /// its policy blocks, and none you've taken back from another agent. Asked
    /// again for every command, so a tab that moved to a blocked domain (while
    /// paused, say) or whose domain was blocked since drops out at once.
    private func allowedTabs(for session: LiveSessionState) -> [ResolvedTab] {
        scopeTabs(for: session).filter { mayUse($0.tab, in: $0.browser, session: session) }
    }

    private func mayUse(_ tab: BrowserTab, in browser: Browser, session: LiveSessionState) -> Bool {
        !isBlockedByPolicy(tab, session: session) && !isHeld(tab, in: browser, from: session)
    }

    /// Whether the tab's page is somewhere the session couldn't open itself:
    /// on Blocked Domains or outside an allow-list, a file on this Mac outside
    /// the folders you approved, or an address that names no site. The page on
    /// screen counts, the one a load is to bring, and the tab's own address,
    /// all it has while asleep: until the next page shows, the one before can
    /// be read and clicked. A blank page is whoever's wrote in it.
    private func isBlockedByPolicy(_ tab: BrowserTab, session: LiveSessionState) -> Bool {
        ([tab.webView?.shownAddress, tab.webView?.url, tab.url] + tab.writers).contains { url in
            guard var url, url != .blank else { return false }
            // A page made in the browser is its maker's: `blob:https://site/…`.
            if url.scheme?.lowercased() == "blob" { url = URL(string: String(url.absoluteString.dropFirst("blob:".count))) ?? url }
            if case .failure = session.policy.validateNavigation(url) { return true }
            return false
        }
    }

    /// Every tab in the session's scope, blocked or not. Only for deciding
    /// what to use; never list or act on these directly (see `allowedTabs`).
    private func scopeTabs(for session: LiveSessionState) -> [ResolvedTab] {
        var result: [ResolvedTab] = []
        var seenTabIDs = Set<UUID>()
        // Prioritize target (frontmost non-private) browser first so shared pinned/favorite tabs
        // resolve to the active window's copy consistently.
        let browsers: [Browser]
        if let front = targetNonPrivateBrowser() {
            browsers = [front] + nonPrivateBrowsers().filter { $0 !== front }
        } else {
            browsers = nonPrivateBrowsers()
        }
        for browser in browsers {
            for space in browser.spaces {
                if let allowedID = session.allowedSpaceID, space.id != allowedID { continue }
                for id in space.allTabIDs {
                    guard seenTabIDs.insert(id).inserted, let tab = browser.tabs[id] else { continue }
                    result.append(ResolvedTab(browser: browser, space: space, tab: tab))
                }
            }
        }
        return result
    }

    /// The tab the session last used, while it's still in scope, blocked or not.
    private func lastActiveTab(for session: LiveSessionState, in scope: [ResolvedTab]) -> ResolvedTab? {
        guard let activeKey = session.activeTabKey else { return nil }
        return scope.first(where: { $0.key == activeKey }) ?? scope.first(where: { $0.tab.id == activeKey.tabID })
    }

    private func resolveActiveTab(for session: LiveSessionState) -> ResolvedTab? {
        let scope = scopeTabs(for: session)
        if let last = lastActiveTab(for: session, in: scope) {
            // Now on a blocked domain, or yours: not used, and not swapped for one
            // of your other tabs either, which commands meant for it would then hit.
            return mayUse(last.tab, in: last.browser, session: session) ? last : nil
        }
        let allowed = scope.filter { mayUse($0.tab, in: $0.browser, session: session) }
        if let open = openTab(for: session, in: scope) {
            if let match = allowed.first(where: { $0.key == open.key }) { return match }
            // One you've taken back: nor is that swapped for another of yours.
            if isHeld(open.tab, in: open.browser, from: session) { return nil }
        }
        return allowed.first
    }

    /// The tab open in the session's space, or in the window with no space of
    /// its own: what a session that hasn't used a tab yet starts with.
    private func openTab(for session: LiveSessionState, in scope: [ResolvedTab]) -> ResolvedTab? {
        guard let browser = targetNonPrivateBrowser() else { return nil }
        let id = session.allowedSpaceID.map { browser.space($0)?.selectedTabID } ?? browser.selectedTab?.id
        return scope.first { $0.tab.id == id && $0.browser === browser }
    }

    private func resolveTab(params: [String: JSONValue], session: LiveSessionState) throws -> ResolvedTab {
        let allowed = allowedTabs(for: session)
        if let requested = params["tab"]?.stringValue, !requested.isEmpty {
            if let uuid = UUID(uuidString: requested), let exact = allowed.first(where: { $0.tab.id == uuid }) {
                return exact
            }
            let lower = requested.lowercased()
            let matches = allowed.filter { $0.tab.id.uuidString.lowercased().hasPrefix(lower) }
            if matches.count == 1 { return matches[0] }
            throw matches.isEmpty ? noTab(requested, for: session) : AgentError.notFound("Tab '\(requested)' not found in allowed scope")
        }
        if let active = resolveActiveTab(for: session) {
            return active
        }
        let scope = scopeTabs(for: session)
        if let last = lastActiveTab(for: session, in: scope), isBlockedByPolicy(last.tab, session: session) {
            throw AgentError.policyBlocked("The current tab is on a page blocked by policy. Pick another tab with 'hop tab <id>' or open one with 'hop open <url> --live'.")
        }
        if let current = lastActiveTab(for: session, in: scope) ?? openTab(for: session, in: scope),
           isHeld(current.tab, in: current.browser, from: session) {
            throw Self.tabHeld
        }
        throw AgentError.notFound("No open tab in allowed scope. Open one with 'hop open <url> --live'.")
    }

    /// Why there's no tab to use by that ID: you've taken it back, or it isn't
    /// there. Never reveals whether one exists outside the session's allowed scope.
    private func noTab(_ requested: String, for session: LiveSessionState) -> AgentError {
        let held = scopeTabs(for: session).contains {
            $0.tab.id.uuidString.lowercased().hasPrefix(requested.lowercased()) && !isBlockedByPolicy($0.tab, session: session)
                && isHeld($0.tab, in: $0.browser, from: session)
        }
        return held ? Self.tabHeld : .notFound("Tab '\(requested)' not found in allowed scope")
    }

    private static let tabHeld = AgentError.paused("The user has taken over this tab in Hop; use another tab, or wait for them to click Resume and retry")
    private static let viewHeld = AgentError.paused("The user has taken over the tab in front in Hop; wait for them to click Resume and retry")

    private func markTabControlled(_ resolved: ResolvedTab, by session: LiveSessionState) {
        let key = resolved.key
        session.activeTabKey = key
        session.commandTabKey = key
        session.dialogRuleIsForAnyTab = false
        letAgentIn(on: resolved.tab, at: key)
        resolved.tab.usedByAgent = true
        if let own = session.ownTabIDs.firstIndex(of: key.tabID) {
            session.ownTabIDs.append(session.ownTabIDs.remove(at: own))
        }
        let inserted = session.touchedTabKeys.insert(key).inserted
        if inserted || controlledTabs[key]?.contains(session.id) != true {
            publishState()
        }
    }

    private func ensureAwakeWebView(
        for resolved: ResolvedTab,
        session: LiveSessionState,
        enableDebugIfNeeded: Bool = false,
        willLoadExplicitURL: Bool = false
    ) async throws -> WKWebView {
        if resolved.tab.webView == nil {
            resolved.browser.wake(resolved.tab)
        }
        if willLoadExplicitURL {
            resolved.tab.wakeLoadGeneration += 1
            resolved.tab.pendingWakeState = nil
            resolved.tab.interactionState = nil
        }
        guard let webView = resolved.tab.webView else {
            throw AgentError.internalError("Failed to wake tab '\(resolved.tab.id.uuidString)'")
        }
        if webView.frame.isEmpty {
            webView.frame = CGRect(x: 0, y: 0, width: 1280, height: 800)
            webView.layoutSubtreeIfNeeded()
        }
        let wantDebug = (enableDebugIfNeeded && session.debugDefault)
            || (session.debugDefault && !session.debugDisabledTabKeys.contains(resolved.key))
        if wantDebug, session.debugTabKeys.insert(resolved.key).inserted {
            syncCapture(on: resolved.tab, in: resolved.browser)
        }
        return webView
    }

    /// Throws once you've stopped the session or paused it since now, even if
    /// you've resumed it by then: what a command found may be what you did.
    private func uninterrupted(_ session: LiveSessionState) -> () throws -> Void {
        let pauses = session.pauses
        return {
            if session.revoked { throw AgentError.unauthorized("Live agent session was stopped by the user in Hop") }
            guard session.pauses == pauses else {
                throw AgentError.paused("The user paused the agent in Hop while this command ran, so its result is dropped. It may have gone through: once they click Resume, look at the page before you retry")
            }
        }
    }

    private func tabInfo(for resolved: ResolvedTab, session: LiveSessionState, titleOverride: String? = nil) -> TabInfo {
        let activeKey = resolveActiveTab(for: session)?.key
        let url = resolved.tab.webView?.url?.absoluteString ?? resolved.tab.url?.absoluteString ?? ""
        let rawTitle = titleOverride
            ?? (resolved.tab.webView?.title?.isEmpty == false ? resolved.tab.webView?.title : nil)
            ?? resolved.tab.title
        return TabInfo(
            id: resolved.tab.id.uuidString,
            url: url,
            title: rawTitle,
            active: resolved.key == activeKey,
            isLoading: resolved.tab.isLoading,
            httpStatus: lastHTTPStatusByTab[resolved.key],
            spaceId: resolved.space.id.uuidString,
            spaceName: resolved.space.name
        )
    }

    private func resolvedTabInfoAfterNavigation(for resolved: ResolvedTab, session: LiveSessionState) async -> TabInfo {
        var title = (resolved.tab.webView?.title?.isEmpty == false ? resolved.tab.webView?.title : nil) ?? resolved.tab.title
        if title.isEmpty, let webView = resolved.tab.webView {
            let docTitle = await driver.documentTitle(on: webView)
            if !docTitle.isEmpty { title = docTitle }
        }
        return tabInfo(for: resolved, session: session, titleOverride: title)
    }

    // MARK: - Live Space & Split Commands

    private func handleSpaces(session: LiveSessionState) throws -> JSONValue {
        guard let browser = targetNonPrivateBrowser() else {
            throw AgentError.internalError("No non-private Hop window is available")
        }
        let spaces = allowedSpaces(for: session).map { space in
            SpaceInfo(
                id: space.id.uuidString,
                name: space.name,
                tint: space.tint.rawValue,
                active: space.id == browser.currentSpaceID,
                // Only the ones there for the agent (see `allowedTabs`).
                tabCount: space.allTabIDs.filter { id in browser.tabs[id].map { mayUse($0, in: browser, session: session) } ?? true }.count
            )
        }
        return .object(["spaces": try JSONValue.fromEncodable(spaces)])
    }

    private func handleSpaceSwitch(params: [String: JSONValue], session: LiveSessionState) throws -> JSONValue {
        guard let query = params["space"]?.stringValue, !query.isEmpty else {
            throw AgentError.invalidParams("Missing space name or ID")
        }
        guard let browser = targetNonPrivateBrowser() else {
            throw AgentError.internalError("No non-private Hop window is available")
        }
        // Search ONLY within this session's allowed Spaces so out-of-scope Space names/UUIDs can never be probed.
        guard let space = findSpace(namedOrID: query, in: allowedSpaces(for: session)) else {
            throw AgentError.notFound("Space '\(query)' not found in allowed scope")
        }
        guard space.id == browser.currentSpaceID || !isViewHeld(in: browser, from: session) else { throw Self.viewHeld }
        browser.switchToSpace(space)
        return .object([
            "id": .string(space.id.uuidString),
            "name": .string(space.name),
            "tint": .string(space.tint.rawValue),
        ])
    }

    private func handleSplit(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        let uninterrupted = uninterrupted(session)
        guard let rawTarget = params["target"]?.stringValue, !rawTarget.isEmpty else {
            throw AgentError.invalidParams("Missing tab ID or URL for split")
        }
        let anchor = try resolveTab(params: params, session: session)
        // A split always comes to the front, with every tab in it.
        let beside = (anchor.browser.split(of: anchor.tab)?.tabIDs ?? []).compactMap { anchor.browser.tabs[$0] }
        guard !isViewHeld(in: anchor.browser, from: session),
              !beside.contains(where: { isYours($0, in: anchor.browser, from: session) }) else { throw Self.viewHeld }
        let timeout = clampedTimeout(params["timeout"]?.doubleValue ?? 30.0)

        let allAllowed = allowedTabs(for: session)
        let allowedInSpace = allAllowed.filter { $0.space.id == anchor.space.id && $0.browser === anchor.browser }
        let matchedTab: ResolvedTab?
        if let uuid = UUID(uuidString: rawTarget) {
            if let inSpace = allowedInSpace.first(where: { $0.tab.id == uuid }) {
                matchedTab = inSpace
            } else if allAllowed.contains(where: { $0.tab.id == uuid }) {
                throw AgentError.invalidParams("Tab '\(rawTarget)' is in another Space; switch to that Space or split with a tab in '\(anchor.space.name)'")
            } else {
                throw noTab(rawTarget, for: session)
            }
        } else {
            let lower = rawTarget.lowercased()
            let prefixInSpace = allowedInSpace.filter { $0.tab.id.uuidString.lowercased().hasPrefix(lower) }
            if prefixInSpace.count == 1 {
                matchedTab = prefixInSpace[0]
            } else if prefixInSpace.count > 1 {
                throw AgentError.invalidParams("Ambiguous tab prefix '\(rawTarget)'; pass more characters of the tab ID")
            } else if rawTarget.count >= 8 && rawTarget.contains("-") && rawTarget.allSatisfy({ $0.isHexDigit || $0 == "-" }) {
                if allAllowed.contains(where: { $0.tab.id.uuidString.lowercased().hasPrefix(lower) }) {
                    throw AgentError.invalidParams("Tab '\(rawTarget)' is in another Space; switch to that Space or split with a tab in '\(anchor.space.name)'")
                }
                throw noTab(rawTarget, for: session)
            } else {
                matchedTab = nil
            }
        }

        if let existing = matchedTab {
            guard existing.tab.id != anchor.tab.id else {
                throw AgentError.invalidParams("Cannot split a tab with itself")
            }
            anchor.browser.openInSplit(existing.tab, beside: anchor.tab, placement: .trailing, focusIncoming: false)
            markTabControlled(existing, by: session)
            return .object([
                "tab": try JSONValue.fromEncodable(tabInfo(for: existing, session: session)),
            ])
        }

        let debugRequested = params["debug"]?.boolValue == true
        if debugRequested && !session.debugDefault {
            throw AgentError.policyBlocked("Console/network capture and WebMCP shim were not enabled when this live session was approved. Reconnect with --debug and enable the consent toggle in Hop.")
        }

        let url = try AgentURLParser.parse(rawTarget)
        if case .failure(let err) = session.policy.validateNavigation(url) {
            throw err
        }
        let newTab = anchor.browser.newTab(nil, in: anchor.space, select: false)
        session.ownTabIDs.append(newTab.id)
        anchor.browser.openInSplit(newTab, beside: anchor.tab, placement: .trailing, focusIncoming: anchor.browser.currentSpaceID == anchor.space.id)
        let resolvedNew = ResolvedTab(browser: anchor.browser, space: anchor.space, tab: newTab)
        markTabControlled(resolvedNew, by: session)
        do {
            _ = try await ensureAwakeWebView(for: resolvedNew, session: session, enableDebugIfNeeded: debugRequested, willLoadExplicitURL: true)
            try await loadAndWait(url: url, on: resolvedNew, session: session, timeout: timeout)
        } catch {
            // Avoid leaving a stray broken split pane behind when initial load fails, unless you've taken it over.
            let failedID = newTab.id
            if anchor.browser.tabs[failedID] === newTab, (try? uninterrupted()) != nil {
                anchor.browser.close(newTab)
            }
            session.activeTabKey = anchor.key
            throw error
        }
        return .object([
            "tab": try JSONValue.fromEncodable(await resolvedTabInfoAfterNavigation(for: resolvedNew, session: session)),
            "status": lastHTTPStatusByTab[resolvedNew.key].map { .int($0) } ?? .null,
        ])
    }

    private func handleDebugToggle(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        let resolved = try resolveTab(params: params, session: session)
        if params["status"]?.boolValue == true {
            let active = session.debugTabKeys.contains(resolved.key)
                || (session.debugDefault && !session.debugDisabledTabKeys.contains(resolved.key))
            return .object([
                "debug": .bool(active),
                "allowed": .bool(session.debugDefault),
                "tabId": .string(resolved.tab.id.uuidString),
            ])
        }
        let enabled = params["enabled"]?.boolValue ?? true
        if enabled && !session.debugDefault {
            throw AgentError.policyBlocked("Console/network capture and WebMCP shim were not enabled when this live session was approved. Reconnect with --debug and enable the consent toggle in Hop.")
        }
        markTabControlled(resolved, by: session)
        let webView = try await ensureAwakeWebView(for: resolved, session: session)
        if enabled {
            session.debugDisabledTabKeys.remove(resolved.key)
            session.debugTabKeys.insert(resolved.key)
            syncCapture(on: resolved.tab, in: resolved.browser)
        } else {
            session.debugDisabledTabKeys.insert(resolved.key)
            session.debugTabKeys.remove(resolved.key)
            let stillDebugged = activeSessions.values.contains { $0.debugTabKeys.contains(resolved.key) }
            if stillDebugged {
                // For another agent, but only if it's at work here.
                syncCapture(on: resolved.tab, in: resolved.browser)
            } else {
                Blocker.shared.setAgentScripts([], on: webView.configuration.userContentController)
                await AgentPageDriver.disableDebugObserverNow(on: webView)
                await AgentPageDriver.disableWebMCPShimNow(on: webView)
            }
        }
        var payload: [String: JSONValue] = [
            "debug": .bool(enabled),
            "allowed": .bool(session.debugDefault),
            "tabId": .string(resolved.tab.id.uuidString),
        ]
        if enabled {
            payload["note"] = .string("Console/network capture and WebMCP shim enabled; reload the tab to capture earlier page-load logs or startup WebMCP tool registrations.")
        }
        return .object(payload)
    }

    // MARK: - Tabs & Navigation

    private func handleTabs(session: LiveSessionState) throws -> JSONValue {
        let list = allowedTabs(for: session).map { tabInfo(for: $0, session: session) }
        return .object(["tabs": try JSONValue.fromEncodable(list)])
    }

    private func handleSelectTab(params: [String: JSONValue], session: LiveSessionState) throws -> JSONValue {
        guard let id = params["id"]?.stringValue, !id.isEmpty else {
            throw AgentError.invalidParams("Missing tab id")
        }
        let resolved = try resolveTab(params: ["tab": .string(id)], session: session)
        markTabControlled(resolved, by: session)
        let inView = resolved.browser.currentSpaceID == resolved.space.id
        if inView || session.scope == .allSpaces, !isViewHeld(in: resolved.browser, from: session) {
            resolved.browser.select(resolved.tab)
        } else {
            if !inView { resolved.space.selectedTabID = resolved.tab.id }
            resolved.browser.wake(resolved.tab)
        }
        return .object(["tab": try JSONValue.fromEncodable(tabInfo(for: resolved, session: session))])
    }

    private func handleOpen(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        guard let rawURL = params["url"]?.stringValue else {
            throw AgentError.invalidParams("Missing url")
        }
        let url = try AgentURLParser.parse(rawURL)
        if case .failure(let err) = session.policy.validateNavigation(url) {
            throw err
        }

        let newTabRequested = params["newTab"]?.boolValue ?? false
        let debugRequested = params["debug"]?.boolValue ?? false
        if debugRequested && !session.debugDefault {
            throw AgentError.policyBlocked("Console/network capture and WebMCP shim were not enabled when this live session was approved. Reconnect with --debug and enable the consent toggle in Hop.")
        }
        let timeout = clampedTimeout(params["timeout"]?.doubleValue ?? 30.0)

        let target: ResolvedTab
        let allowed = allowedTabs(for: session)
        if !newTabRequested, params["tab"]?.stringValue?.isEmpty == false {
            target = try resolveTab(params: params, session: session)
        } else if !newTabRequested,
                  let own = session.ownTabIDs.reversed().lazy.compactMap({ id in allowed.first { $0.tab.id == id && !$0.tab.isPinned } }).first {
            target = own
        } else {
            guard let browser = targetNonPrivateBrowser() else {
                throw AgentError.internalError("No non-private Hop window is available")
            }
            let space: Space
            if let allowedID = session.allowedSpaceID {
                guard let found = browser.space(allowedID) else {
                    throw AgentError.notFound("Allowed Space no longer exists")
                }
                space = found
            } else {
                space = browser.currentSpace
            }
            let inView = browser.currentSpaceID == space.id
            // Selecting it would close a page you have in Peek.
            let created = browser.newTab(nil, in: space, select: inView && browser.peek == nil && !isViewHeld(in: browser, from: session))
            if !inView {
                space.selectedTabID = created.id
            }
            session.ownTabIDs.append(created.id)
            target = ResolvedTab(browser: browser, space: space, tab: created)
        }

        markTabControlled(target, by: session)
        _ = try await ensureAwakeWebView(for: target, session: session, enableDebugIfNeeded: debugRequested, willLoadExplicitURL: true)
        try await loadAndWait(url: url, on: target, session: session, timeout: timeout)
        return .object([
            "tab": try JSONValue.fromEncodable(await resolvedTabInfoAfterNavigation(for: target, session: session)),
            "status": lastHTTPStatusByTab[target.key].map { .int($0) } ?? .null,
        ])
    }

    private func handleGoto(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        guard let rawURL = params["url"]?.stringValue else {
            throw AgentError.invalidParams("Missing url")
        }
        let url = try AgentURLParser.parse(rawURL)
        if case .failure(let err) = session.policy.validateNavigation(url) {
            throw err
        }
        let debugRequested = params["debug"]?.boolValue == true
        if debugRequested && !session.debugDefault {
            throw AgentError.policyBlocked("Console/network capture and WebMCP shim were not enabled when this live session was approved. Reconnect with --debug and enable the consent toggle in Hop.")
        }
        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        _ = try await ensureAwakeWebView(for: resolved, session: session, enableDebugIfNeeded: debugRequested, willLoadExplicitURL: true)
        let timeout = clampedTimeout(params["timeout"]?.doubleValue ?? 30.0)
        try await loadAndWait(url: url, on: resolved, session: session, timeout: timeout)
        return .object([
            "tab": try JSONValue.fromEncodable(await resolvedTabInfoAfterNavigation(for: resolved, session: session)),
            "status": lastHTTPStatusByTab[resolved.key].map { .int($0) } ?? .null,
        ])
    }

    private func handleCloseTab(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        var lookup = params
        if let id = params["id"]?.stringValue { lookup["tab"] = .string(id) }
        let resolved = try resolveTab(params: lookup, session: session)
        let closedID = resolved.tab.id
        let winID = resolved.browser.windowID
        if session.scope == .agentSpace {
            resolved.browser.close(resolved.tab)
        } else {
            let stillRunning = uninterrupted(session)
            let isClosed = await resolved.browser.closeForAgent(resolved.tab) { [weak self] in
                (try? stillRunning()) != nil && self?.allowedTabs(for: session).contains { $0.key == resolved.key } == true
            }
            guard isClosed else {
                try stillRunning()
                throw Self.pageStayed
            }
        }
        tabClosed(closedID, in: winID)
        return .object(["closed": .string(closedID.uuidString)])
    }

    private func handleHistoryNav(params: [String: JSONValue], session: LiveSessionState, forward: Bool) async throws -> JSONValue {
        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        let webView = try await ensureAwakeWebView(for: resolved, session: session)
        let timeout = clampedTimeout(params["timeout"]?.doubleValue ?? 30.0)
        let canMove = forward ? webView.canGoForward : webView.canGoBack
        guard canMove else {
            throw AgentError.invalidParams(forward ? "Cannot go forward" : "Cannot go back")
        }
        // As in `loadAndWait`.
        if let page = forward ? webView.backForwardList.forwardItem : webView.backForwardList.backItem {
            try verdict(on: page.url, for: controllingStates(for: resolved.tab, in: resolved.browser)).get()
        }
        lastHTTPStatusByTab[resolved.key] = nil
        try await runNavigationAndWait(on: resolved, session: session, timeout: timeout) {
            forward ? webView.goForward() : webView.goBack()
        }
        return .object(["tab": try JSONValue.fromEncodable(await resolvedTabInfoAfterNavigation(for: resolved, session: session))])
    }

    private func handleReload(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        let webView = try await ensureAwakeWebView(for: resolved, session: session)
        let timeout = clampedTimeout(params["timeout"]?.doubleValue ?? 30.0)
        lastHTTPStatusByTab[resolved.key] = nil
        try await runNavigationAndWait(on: resolved, session: session, timeout: timeout) {
            webView.reload()
        }
        return .object(["tab": try JSONValue.fromEncodable(await resolvedTabInfoAfterNavigation(for: resolved, session: session))])
    }

    private func handleShow(params: [String: JSONValue], session: LiveSessionState) throws -> JSONValue {
        let resolved = try resolveTab(params: params, session: session)
        // Bringing up another window would take the keyboard from the one in front.
        let held = [resolved.browser, targetNonPrivateBrowser()].contains { $0.map { isViewHeld(in: $0, from: session) } ?? false }
        guard !held else { throw Self.viewHeld }
        // Switch Hop to this tab/Space and surface its window without stealing keyboard focus.
        resolved.browser.select(resolved.tab)
        if !Store.isScratch {
            if NSApp.isHidden { NSApp.unhideWithoutActivation() }
            if let window = resolved.browser.window {
                if window.isMiniaturized { window.deminiaturize(nil) }
                if !window.isVisible { window.orderFront(nil) }
            }
        }
        return .object([
            "shown": .bool(true),
            "tabId": .string(resolved.tab.id.uuidString),
            "spaceName": .string(resolved.space.name),
            "title": .string(resolved.tab.title),
        ])
    }

    private func loadAndWait(url: URL, on resolved: ResolvedTab, session: LiveSessionState, timeout: TimeInterval) async throws {
        guard let webView = resolved.tab.webView else {
            throw AgentError.internalError("Tab webView is unavailable")
        }
        // WebKit doesn't say when a load is refused before it starts.
        try verdict(on: url, for: controllingStates(for: resolved.tab, in: resolved.browser)).get()
        let currentURL = webView.url
        let sameDoc: Bool = {
            guard let cur = currentURL else { return false }
            return TabController.withoutFragment(cur) == TabController.withoutFragment(url)
        }()

        resolved.tab.wakeLoadGeneration += 1
        resolved.tab.pendingWakeState = nil
        resolved.tab.interactionState = nil
        resolved.tab.url = url
        resolved.browser.closePageViews(of: resolved.tab)
        resolved.browser.scheduleSave()

        if sameDoc && url.fragment != nil {
            _ = WebFactory.load(url, in: webView)
            try? await Task.sleep(for: .milliseconds(40))
            return
        }

        lastHTTPStatusByTab[resolved.key] = nil
        try await runNavigationAndWait(on: resolved, session: session, timeout: timeout) {
            WebFactory.load(url, in: webView)
        }
    }

    private func runNavigationAndWait(on resolved: ResolvedTab, session: LiveSessionState, timeout: TimeInterval, start: () -> WKNavigation?) async throws {
        let key = resolved.key
        if let existing = navWaiters.removeValue(forKey: key) {
            existing.resolve(.failure(AgentError.navigationFailed("Superseded by a newer navigation")))
        }
        lastPolicyErrorByTab.removeValue(forKey: key)

        final class WaiterBox: @unchecked Sendable {
            var waiter: LiveNavWaiter?
        }
        let box = WaiterBox()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                // Register the waiter BEFORE invoking `start()` so a synchronous completion
                // (e.g. bfcache hit) can never be missed.
                let waiter = LiveNavWaiter(sessionID: session.id, navigation: nil, continuation: continuation)
                box.waiter = waiter
                self.navWaiters[key] = waiter
                let nav = start()
                if waiter.isResolved {
                    return
                }
                if nav == nil {
                    if self.navWaiters[key] === waiter {
                        self.navWaiters.removeValue(forKey: key)
                    }
                    waiter.resolve(.success(()))
                    return
                }
                waiter.navigation = nav
                waiter.timeoutTask = Task { @MainActor [weak self, weak waiter] in
                    try? await Task.sleep(for: .milliseconds(Int(timeout * 1000)))
                    guard let self, let waiter, self.navWaiters[key] === waiter else { return }
                    self.navWaiters.removeValue(forKey: key)
                    waiter.resolve(.failure(AgentError.timeout("Navigation timed out after \(Int(timeout))s")))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let waiter = box.waiter, self.navWaiters[key] === waiter else { return }
                self.navWaiters.removeValue(forKey: key)
                waiter.resolve(.failure(AgentError.timeout("Navigation was cancelled")))
            }
        }
    }

    // MARK: - Observation & Interaction

    private func handleSnapshot(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        let webView = try await ensureAwakeWebView(for: resolved, session: session)
        let options = SnapshotOptions(
            interactiveOnly: params["interactiveOnly"]?.boolValue ?? false,
            compact: params["compact"]?.boolValue ?? false,
            selector: params["selector"]?.stringValue,
            maxDepth: params["maxDepth"]?.intValue,
            maxChars: params["maxChars"]?.intValue ?? 40_000
        )
        let snap = try await driver.snapshot(on: webView, options: options, isPDF: resolved.tab.pdfName != nil)
        return try JSONValue.fromEncodable(snap)
    }

    private func handleText(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        let webView = try await ensureAwakeWebView(for: resolved, session: session)
        return try await driver.text(
            on: webView,
            reader: params["reader"]?.boolValue ?? false,
            selector: params["selector"]?.stringValue,
            maxChars: params["maxChars"]?.intValue ?? 60_000,
            isPDF: resolved.tab.pdfName != nil
        )
    }

    private func handleScreenshot(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        let uninterrupted = uninterrupted(session)
        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        let webView = try await ensureAwakeWebView(for: resolved, session: session)
        let outURL: URL
        if let raw = params["path"]?.stringValue, !raw.isEmpty {
            switch session.policy.validateOutputFile(
                raw,
                requiredExtension: "png",
                restrictToAllowedRoots: true,
                restrictToTempNoOverwrite: session.readOnly,
                allowWorkingDirectory: false
            ) {
            case .success(let validated): outURL = validated
            case .failure(let err): throw err
            }
        } else {
            outURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("hop-live-screenshot-\(UUID().uuidString.prefix(8)).png")
        }
        return try await driver.screenshot(
            on: webView,
            to: outURL,
            fullPage: params["fullPage"]?.boolValue ?? false,
            target: params["element"]?.stringValue,
            allowOverwrite: !session.readOnly,
            retina: params["retina"]?.boolValue ?? false,
            check: uninterrupted
        )
    }

    private func handlePDF(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        let uninterrupted = uninterrupted(session)
        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        let webView = try await ensureAwakeWebView(for: resolved, session: session)
        let mode = params["mode"]?.stringValue ?? "text"
        let outURL: URL?
        if let raw = params["path"]?.stringValue, !raw.isEmpty {
            switch session.policy.validateOutputFile(
                raw,
                requiredExtension: "pdf",
                restrictToAllowedRoots: true,
                restrictToTempNoOverwrite: session.readOnly,
                allowWorkingDirectory: false
            ) {
            case .success(let validated): outURL = validated
            case .failure(let err): throw err
            }
        } else {
            outURL = nil
        }
        let cachedData = resolved.tab.pdfViewer?.currentData()
        return try await driver.pdf(
            on: webView,
            mode: mode,
            outputURL: outURL,
            cachedPDFData: cachedData,
            allowOverwrite: !session.readOnly,
            check: uninterrupted
        )
    }

    private func handleClick(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        let uninterrupted = uninterrupted(session)
        guard let target = params["target"]?.stringValue, !target.isEmpty else {
            throw AgentError.invalidParams("Missing click target")
        }
        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        let webView = try await ensureAwakeWebView(for: resolved, session: session)
        let trusted = params["trusted"]?.boolValue ?? false
        // Asked before every press: you may have stopped or paused the agent,
        // or gone to another tab or page, since the one before.
        let stillAllowed: () throws -> Void = {
            try uninterrupted()
            guard self.allowedTabs(for: session).contains(where: { $0.tab === resolved.tab }) else {
                throw AgentError.policyBlocked("The tab is now out of the session's reach.")
            }
            guard resolved.browser.isShowing(resolved.tab), !resolved.browser.isCovered(resolved.tab) else {
                throw AgentError.policyBlocked("Trusted clicks require the tab to be visible and uncovered in Hop (run 'hop show --live' first, or omit --trusted)")
            }
            guard let win = webView.window, win.isVisible, !win.isMiniaturized else {
                throw AgentError.policyBlocked("Trusted clicks require Hop's window to be visible on screen (run 'hop show --live' first, or omit --trusted)")
            }
        }
        if trusted { try stillAllowed() }
        return try await driver.click(
            on: webView,
            target: target,
            button: params["button"]?.stringValue ?? "left",
            clickCount: params["clickCount"]?.intValue ?? 1,
            trusted: trusted,
            check: {
                try stillAllowed()
                #if DEBUG
                self.onTrustedPressForTesting?()
                #endif
            }
        )
    }

    private func handleHover(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        guard let target = params["target"]?.stringValue, !target.isEmpty else {
            throw AgentError.invalidParams("Missing hover target")
        }
        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        let webView = try await ensureAwakeWebView(for: resolved, session: session)
        return try await driver.hover(on: webView, target: target)
    }

    private func handleFill(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        guard let target = params["target"]?.stringValue, !target.isEmpty,
              let value = params["value"]?.stringValue else {
            throw AgentError.invalidParams("fill requires target and value")
        }
        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        let webView = try await ensureAwakeWebView(for: resolved, session: session)
        return try await driver.fill(on: webView, target: target, value: value)
    }

    private func handleType(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        guard let text = params["text"]?.stringValue else {
            throw AgentError.invalidParams("type requires text")
        }
        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        let webView = try await ensureAwakeWebView(for: resolved, session: session)
        return try await driver.typeText(on: webView, text: text)
    }

    private func handlePress(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        guard let key = params["key"]?.stringValue, !key.isEmpty else {
            throw AgentError.invalidParams("press requires key")
        }
        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        let webView = try await ensureAwakeWebView(for: resolved, session: session)
        let trusted = params["trusted"]?.boolValue ?? false
        if trusted {
            guard resolved.browser.isShowing(resolved.tab), !resolved.browser.isCovered(resolved.tab) else {
                throw AgentError.policyBlocked("Trusted key events require the tab to be visible and uncovered in Hop (run 'hop show --live' first, or omit --trusted)")
            }
            guard let win = webView.window, win.isVisible, !win.isMiniaturized else {
                throw AgentError.policyBlocked("Trusted key events require Hop's window to be visible on screen (run 'hop show --live' first, or omit --trusted)")
            }
        }
        // Live mode blocks trusted Cmd/Ctrl/Option chords so unhandled keys can never trigger
        // Hop menu key equivalents (Cmd+W / Cmd+Q / Cmd+Shift+W) across Space scopes.
        return try await driver.press(
            on: webView,
            key: key,
            trusted: trusted,
            allowCommandShortcuts: false
        )
    }

    private func handleSelect(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        guard let target = params["target"]?.stringValue, !target.isEmpty,
              let value = params["value"]?.stringValue else {
            throw AgentError.invalidParams("select requires target and value")
        }
        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        let webView = try await ensureAwakeWebView(for: resolved, session: session)
        return try await driver.select(on: webView, target: target, value: value)
    }

    private func handleCheck(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        guard let target = params["target"]?.stringValue, !target.isEmpty else {
            throw AgentError.invalidParams("check requires target")
        }
        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        let webView = try await ensureAwakeWebView(for: resolved, session: session)
        return try await driver.check(on: webView, target: target, checked: params["checked"]?.boolValue ?? true)
    }

    private func handleScroll(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        let webView = try await ensureAwakeWebView(for: resolved, session: session)
        return try await driver.scroll(
            on: webView,
            direction: params["direction"]?.stringValue,
            target: params["target"]?.stringValue,
            amount: params["amount"]?.intValue
        )
    }

    private func handleUpload(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        guard let target = params["target"]?.stringValue, !target.isEmpty,
              let rawPath = params["path"]?.stringValue, !rawPath.isEmpty else {
            throw AgentError.invalidParams("upload requires target and file path")
        }
        let fileURL: URL
        switch session.policy.validateUploadFile(rawPath, workingDirectory: nil, allowWorkingDirectory: false) {
        case .success(let validated): fileURL = validated
        case .failure(let err): throw err
        }

        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        let webView = try await ensureAwakeWebView(for: resolved, session: session)
        let pending = PendingUpload(sessionID: session.id, urls: [fileURL])
        pendingUploadsByTab[resolved.key] = pending
        defer {
            if pendingUploadsByTab[resolved.key] === pending {
                pendingUploadsByTab.removeValue(forKey: resolved.key)
            }
        }
        _ = try await driver.click(on: webView, target: target, button: "left", clickCount: 1, trusted: false)
        let deadline = ContinuousClock.now + .milliseconds(1500)
        while !pending.consumed && !session.revoked && !session.paused && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(30))
        }
        if session.revoked {
            throw AgentError.unauthorized("Live agent session was stopped by the user in Hop")
        }
        if session.paused {
            throw AgentError.paused("Agent session was paused by the user in Hop")
        }
        guard pending.consumed else {
            throw AgentError.invalidParams("Target '\(target)' did not trigger a file picker (<input type=\"file\">)")
        }
        return .object(["uploaded": .string(fileURL.path)])
    }

    private func handleDialogRPC(params: [String: JSONValue], session: LiveSessionState) throws -> JSONValue {
        if params["clear"]?.boolValue == true {
            let cleared = session.dialogHistory.count
            session.dialogHistory.removeAll()
            return .object(["cleared": .int(cleared)])
        }
        if let rawAction = params["action"]?.stringValue {
            guard let action = DialogAction(rawValue: rawAction.lowercased()) else {
                throw AgentError.invalidParams("Invalid dialog action '\(rawAction)' (expected accept or dismiss)")
            }
            session.dialogRule = DialogRule(action: action, text: params["text"]?.stringValue)
            session.dialogRuleIsForAnyTab = session.activeTabKey == nil && session.commandTabKey == nil
            return .object(["armed": .string(action.rawValue)])
        }
        return .object(["dialogs": try JSONValue.fromEncodable(session.dialogHistory)])
    }

    private func handleWait(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        let uninterrupted = uninterrupted(session)
        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        let webView = try await ensureAwakeWebView(for: resolved, session: session)
        let kind = params["kind"]?.stringValue ?? "load"
        let value = params["value"]?.stringValue
        let timeout = clampedTimeout(params["timeout"]?.doubleValue ?? 20.0)
        // Asked before every look at the page and once more at the end: you may
        // pause the agent, the tab move to a blocked domain, or its domain be
        // blocked, mid-wait. It stops at once, so nothing found there, nor how
        // long it took, goes back.
        let stillAllowed: () throws -> Void = {
            #if DEBUG
            self.onWaitCheckForTesting?()
            #endif
            try uninterrupted()
            if self.isBlockedByPolicy(resolved.tab, session: session) {
                throw AgentError.policyBlocked("The tab is now on a page blocked by policy.")
            }
        }
        let result = try await driver.wait(on: webView, kind: kind, value: value, timeoutSeconds: timeout,
                                           countsRequests: session.debugTabKeys.contains(resolved.key), check: stillAllowed)
        try stillAllowed()
        return result
    }

    private func handleConsole(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        guard session.debugDefault else {
            throw AgentError.policyBlocked("Console capture was not enabled when this live session was approved. Reconnect with --debug and enable the consent toggle in Hop.")
        }
        let debugEnabled = session.debugTabKeys.contains(resolved.key)
            || !session.debugDisabledTabKeys.contains(resolved.key)
        guard debugEnabled else {
            throw AgentError.policyBlocked("Console capture is off for this tab. Run 'hop debug on --live' to re-enable it.")
        }
        let webView = try await ensureAwakeWebView(for: resolved, session: session)
        let entries = try await driver.consoleEntries(
            on: webView,
            level: params["level"]?.stringValue,
            clear: params["clear"]?.boolValue ?? false
        )
        return .object(["entries": try JSONValue.fromEncodable(entries)])
    }

    private func handleNetwork(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        guard session.debugDefault else {
            throw AgentError.policyBlocked("Network capture was not enabled when this live session was approved. Reconnect with --debug and enable the consent toggle in Hop.")
        }
        let debugEnabled = session.debugTabKeys.contains(resolved.key)
            || !session.debugDisabledTabKeys.contains(resolved.key)
        guard debugEnabled else {
            throw AgentError.policyBlocked("Network capture is off for this tab. Run 'hop debug on --live' to re-enable it.")
        }
        let webView = try await ensureAwakeWebView(for: resolved, session: session)
        let entries = try await driver.networkEntries(
            on: webView,
            failedOnly: params["failedOnly"]?.boolValue ?? false,
            clear: params["clear"]?.boolValue ?? false
        )
        return .object(["entries": try JSONValue.fromEncodable(entries)])
    }

    private func handleEval(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        let uninterrupted = uninterrupted(session)
        guard session.allowEval && session.policy.allowEval else {
            throw AgentError.policyBlocked("JavaScript evaluation (eval) was not enabled for this live session")
        }
        guard let expression = params["expression"]?.stringValue, !expression.isEmpty else {
            throw AgentError.invalidParams("eval requires an expression")
        }
        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        let webView = try await ensureAwakeWebView(for: resolved, session: session)
        let val = try await driver.evaluate(on: webView, expression: expression, policy: session.policy, check: uninterrupted)
        return .object(["value": val])
    }

    private func handleListTools(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        let webView = try await ensureAwakeWebView(for: resolved, session: session)
        let tools = try await driver.listWebMCPTools(on: webView)
        return .object(["tools": try JSONValue.fromEncodable(tools)])
    }

    private func handleCallTool(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        let uninterrupted = uninterrupted(session)
        guard let name = params["name"]?.stringValue, !name.isEmpty else {
            throw AgentError.invalidParams("call_tool requires 'name'")
        }
        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        let webView = try await ensureAwakeWebView(for: resolved, session: session)
        let args = params["arguments"]?.objectValue ?? [:]
        let timeout = params["timeout"]?.doubleValue ?? 15.0
        return try await driver.callWebMCPTool(on: webView, name: name, arguments: args, timeoutSeconds: timeout, check: uninterrupted)
    }

    /// Inspects or clears cookies strictly scoped to the active tab's host in its profile store.
    /// Never exposes raw cookie values (especially `HttpOnly` session cookies).
    private func handleCookies(params: [String: JSONValue], session: LiveSessionState) async throws -> JSONValue {
        let uninterrupted = uninterrupted(session)
        let resolved = try resolveTab(params: params, session: session)
        markTabControlled(resolved, by: session)
        let host = (resolved.tab.webView?.url?.host() ?? resolved.tab.url?.host())?.lowercased()
        let store = resolved.browser.dataStore(for: resolved.space.profileID).httpCookieStore
        let action = (params["action"]?.stringValue ?? "list").lowercased()
        let all = await store.allCookies()

        let matching: [HTTPCookie]
        if let host, !host.isEmpty {
            matching = all.filter { cookie in
                let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                return host == domain || host.hasSuffix("." + domain)
            }
        } else {
            matching = []
        }

        if action == "clear" {
            for cookie in matching {
                try uninterrupted()
                await store.deleteCookie(cookie)
            }
            return .object(["cleared": .int(matching.count), "host": host.map { .string($0) } ?? .null])
        }

        let items: [JSONValue] = matching.map { c in
            .object([
                "name": .string(c.name),
                "domain": .string(c.domain),
                "path": .string(c.path),
                "secure": .bool(c.isSecure),
                "httpOnly": .bool(c.isHTTPOnly),
            ])
        }
        return .object(["cookies": .array(items), "host": host.map { .string($0) } ?? .null])
    }

    // MARK: - Helpers

    private func clampedTimeout(_ seconds: TimeInterval) -> TimeInterval {
        guard seconds.isFinite else { return 30.0 }
        return max(0.5, min(120.0, seconds))
    }
}
