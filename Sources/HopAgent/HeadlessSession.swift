import AppKit
import Foundation
import WebKit

private nonisolated func clampNavTimeout(_ seconds: TimeInterval) -> TimeInterval {
    guard seconds.isFinite else { return 30.0 }
    return max(0.5, min(120.0, seconds))
}

private nonisolated func urlWithoutFragment(_ url: URL) -> String {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
        return url.absoluteString
    }
    components.fragment = nil
    return components.string ?? url.absoluteString
}

/// One tab inside a `HeadlessSession`.
final class HeadlessTab: NSObject, WKNavigationDelegate, WKUIDelegate {
    let id: String
    let webView: WKWebView
    weak var session: HeadlessSession?

    var httpStatus: Int?
    var mainFramePolicyError: AgentError?
    var pendingUploadURLs: [URL]?
    var uploadConsumed = false
    var nextDialogRule: DialogRule?
    var dialogHistory: [DialogEvent] = []
    var fallbackTitle: String = ""

    private var navWaiter: NavWaiter?
    private var committedNavigation: WKNavigation?
    private var lastURL: String = "about:blank"

    private final class NavWaiter {
        var navigation: WKNavigation?
        private var continuation: CheckedContinuation<Result<Int?, AgentError>, Never>?
        private var timer: Task<Void, Never>?

        init(timeout: TimeInterval, continuation: CheckedContinuation<Result<Int?, AgentError>, Never>) {
            let clamped = clampNavTimeout(timeout)
            self.continuation = continuation
            self.timer = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(Int(clamped * 1000)))
                self?.finish(.failure(.timeout("Navigation timed out after \(Int(clamped))s")))
            }
        }

        func matches(_ nav: WKNavigation?) -> Bool {
            guard let expected = navigation else { return true }
            return nav === expected
        }

        func finish(_ result: Result<Int?, AgentError>) {
            guard let cont = continuation else { return }
            continuation = nil
            timer?.cancel()
            timer = nil
            cont.resume(returning: result)
        }
    }

    init(id: String, webView: WKWebView, session: HeadlessSession) {
        self.id = id
        self.webView = webView
        self.session = session
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
    }

    func info(active: Bool) -> TabInfo {
        let title = (webView.title?.isEmpty == false) ? (webView.title ?? "") : fallbackTitle
        return TabInfo(
            id: id,
            url: webView.url?.absoluteString ?? lastURL,
            title: title,
            active: active,
            isLoading: webView.isLoading,
            httpStatus: httpStatus
        )
    }

    func close() {
        navWaiter?.finish(.failure(.internalError("Tab closed during navigation")))
        navWaiter = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        webView.removeFromSuperview()
        let closeSel = NSSelectorFromString("_close")
        if webView.responds(to: closeSel) {
            webView.perform(closeSel)
        }
    }

    func navigate(to url: URL, timeout: TimeInterval = 30.0) async -> Result<Int?, AgentError> {
        guard let session else { return .failure(.internalError("Session closed")) }
        if case .failure(let err) = session.policy.validateNavigation(url) {
            return .failure(err)
        }

        // Same-document fragment jump (when the destination URL has a fragment and only the
        // fragment differs or matches): WebKit may complete without firing didFinish.
        // Navigating from `page#a` to `page` (no fragment) is a real reload and takes the full path.
        if let current = webView.url, !webView.isLoading,
           url.fragment != nil,
           urlWithoutFragment(current) == urlWithoutFragment(url) {
            lastURL = url.absoluteString
            _ = webView.load(URLRequest(url: url))
            try? await Task.sleep(for: .milliseconds(40))
            return .success(httpStatus)
        }

        // Cancel any previous in-flight waiter.
        navWaiter?.finish(.failure(.navigationFailed("Superseded by a new navigation")))
        navWaiter = nil
        committedNavigation = nil
        mainFramePolicyError = nil
        httpStatus = nil
        fallbackTitle = ""
        lastURL = url.absoluteString

        return await withCheckedContinuation { cont in
            let waiter = NavWaiter(timeout: timeout, continuation: cont)
            self.navWaiter = waiter
            let nav: WKNavigation?
            if url.isFileURL {
                let allowedReadRoot = session.allowedReadRoot(for: url) ?? url.deletingLastPathComponent()
                nav = self.webView.loadFileURL(url, allowingReadAccessTo: allowedReadRoot)
            } else {
                nav = self.webView.load(URLRequest(url: url))
            }
            waiter.navigation = nav
            if nav == nil {
                self.finishNavigation(.success(self.httpStatus), for: nil)
            }
        }
    }

    func reloadAndWait(timeout: TimeInterval = 30.0) async -> Result<Int?, AgentError> {
        navWaiter?.finish(.failure(.navigationFailed("Superseded by reload")))
        navWaiter = nil
        committedNavigation = nil
        mainFramePolicyError = nil
        httpStatus = nil
        fallbackTitle = ""
        return await withCheckedContinuation { cont in
            let waiter = NavWaiter(timeout: timeout, continuation: cont)
            self.navWaiter = waiter
            let nav = self.webView.reload()
            waiter.navigation = nav
            if nav == nil {
                self.finishNavigation(.success(self.httpStatus), for: nil)
            }
        }
    }

    func goBackAndWait(timeout: TimeInterval = 30.0) async -> Result<Int?, AgentError> {
        guard webView.canGoBack else {
            return .failure(.invalidParams("Tab cannot go back"))
        }
        navWaiter?.finish(.failure(.navigationFailed("Superseded by back navigation")))
        navWaiter = nil
        committedNavigation = nil
        mainFramePolicyError = nil
        httpStatus = nil
        fallbackTitle = ""
        return await withCheckedContinuation { cont in
            let waiter = NavWaiter(timeout: timeout, continuation: cont)
            self.navWaiter = waiter
            let nav = self.webView.goBack()
            waiter.navigation = nav
            if nav == nil {
                self.finishNavigation(.success(self.httpStatus), for: nil)
            }
        }
    }

    func goForwardAndWait(timeout: TimeInterval = 30.0) async -> Result<Int?, AgentError> {
        guard webView.canGoForward else {
            return .failure(.invalidParams("Tab cannot go forward"))
        }
        navWaiter?.finish(.failure(.navigationFailed("Superseded by forward navigation")))
        navWaiter = nil
        committedNavigation = nil
        mainFramePolicyError = nil
        httpStatus = nil
        fallbackTitle = ""
        return await withCheckedContinuation { cont in
            let waiter = NavWaiter(timeout: timeout, continuation: cont)
            self.navWaiter = waiter
            let nav = self.webView.goForward()
            waiter.navigation = nav
            if nav == nil {
                self.finishNavigation(.success(self.httpStatus), for: nil)
            }
        }
    }

    private func finishNavigation(_ result: Result<Int?, AgentError>, for navigation: WKNavigation?) {
        guard let waiter = navWaiter, waiter.matches(navigation) else { return }
        navWaiter = nil
        waiter.finish(result)
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let session else { return .cancel }
        guard let url = navigationAction.request.url else { return .cancel }

        let isMainFrame = navigationAction.targetFrame?.isMainFrame != false
        if isMainFrame {
            switch session.policy.validateNavigation(url) {
            case .success:
                return .allow
            case .failure(let err):
                // Only record policy error when we have an active waiter for a main-frame navigation.
                if navWaiter != nil {
                    mainFramePolicyError = err
                }
                return .cancel
            }
        } else {
            // Subframes: allow about:blank/data/blob, and enforce the same domain & file policy on http/https/file.
            let scheme = (url.scheme ?? "").lowercased()
            if scheme == "data" || scheme == "blob" {
                return .allow
            }
            if case .success = session.policy.validateNavigation(url) {
                return .allow
            }
            return .cancel
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if navigationResponse.isForMainFrame, let http = navigationResponse.response as? HTTPURLResponse {
            httpStatus = http.statusCode
        }
        if !navigationResponse.canShowMIMEType {
            if navigationResponse.isForMainFrame && navWaiter != nil {
                mainFramePolicyError = .policyBlocked(
                    "Automatic downloads are disabled in headless mode (MIME: \(navigationResponse.response.mimeType ?? "unknown"))"
                )
            }
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        committedNavigation = navigation
        lastURL = webView.url?.absoluteString ?? lastURL
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        lastURL = webView.url?.absoluteString ?? lastURL
        finishNavigation(.success(httpStatus), for: navigation)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard let waiter = navWaiter, waiter.matches(navigation) else { return }
        if let policyErr = mainFramePolicyError {
            mainFramePolicyError = nil
            finishNavigation(.failure(policyErr), for: navigation)
            return
        }
        let nsErr = error as NSError
        // WebKit can report post-commit NSURLErrorCancelled (-999) without calling didFinish
        // when restoring a page from bfcache (e.g. goBack/goForward with an aborted sub-load).
        // If this exact navigation already committed and wasn't superseded, treat it as complete.
        if nsErr.domain == NSURLErrorDomain, nsErr.code == NSURLErrorCancelled,
           committedNavigation === navigation {
            lastURL = webView.url?.absoluteString ?? lastURL
            finishNavigation(.success(httpStatus), for: navigation)
            return
        }
        finishNavigation(.failure(.navigationFailed(error.localizedDescription)), for: navigation)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard let waiter = navWaiter, waiter.matches(navigation) else { return }
        if let policyErr = mainFramePolicyError {
            mainFramePolicyError = nil
            finishNavigation(.failure(policyErr), for: navigation)
            return
        }
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain, nsErr.code == NSURLErrorCancelled {
            finishNavigation(.failure(.navigationFailed("Navigation cancelled")), for: navigation)
            return
        }
        finishNavigation(.failure(.navigationFailed(error.localizedDescription)), for: navigation)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        mainFramePolicyError = nil
        let waiter = navWaiter
        navWaiter = nil
        waiter?.finish(.failure(.navigationFailed("WebContent process terminated")))
    }

    // MARK: - WKUIDelegate

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let session else { return nil }
        if let url = navigationAction.request.url, case .failure = session.policy.validateNavigation(url) {
            return nil
        }
        return session.openPopupTab(configuration: configuration)?.webView
    }

    func webViewDidClose(_ webView: WKWebView) {
        session?.closeTab(id: id)
    }

    private func recordDialog(kind: String, message: String, defaultText: String?, handled: String) {
        dialogHistory.append(DialogEvent(
            ts: Date().timeIntervalSince1970,
            kind: kind,
            message: message,
            defaultText: defaultText,
            handled: handled
        ))
        if dialogHistory.count > 50 {
            dialogHistory.removeFirst(dialogHistory.count - 50)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        let rule = nextDialogRule
        nextDialogRule = nil
        let action = rule?.action.rawValue ?? "accept"
        recordDialog(kind: "alert", message: message, defaultText: nil, handled: action)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        let rule = nextDialogRule
        nextDialogRule = nil
        let accept = rule?.action == .accept
        recordDialog(kind: "confirm", message: message, defaultText: nil, handled: accept ? "accept" : "dismiss")
        return accept
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
        let rule = nextDialogRule
        nextDialogRule = nil
        if let rule, rule.action == .accept {
            let reply = rule.text ?? defaultText ?? ""
            recordDialog(kind: "prompt", message: prompt, defaultText: defaultText, handled: "accept")
            return reply
        }
        recordDialog(kind: "prompt", message: prompt, defaultText: defaultText, handled: "dismiss")
        return nil
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        if let urls = pendingUploadURLs, !urls.isEmpty {
            pendingUploadURLs = nil
            uploadConsumed = true
            completionHandler(parameters.allowsMultipleSelection ? urls : [urls[0]])
        } else {
            completionHandler(nil)
        }
    }

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        .deny
    }
}

// MARK: - Headless Session Controller

/// Standalone headless (or `--headed`) WebKit browser session backed by `WKWebsiteDataStore.nonPersistent()`.
/// Hosts multiple tabs inside a single sized backing `NSWindow` (kept off-screen unless `--headed` or `show` is called).
public final class HeadlessSession {
    public let sessionName: String
    public let policy: AgentPolicy
    public private(set) var viewport: ViewportSize
    public private(set) var isHeaded: Bool

    private let driver = AgentPageDriver()
    private let dataStore: WKWebsiteDataStore
    private let window: NSWindow
    private let launchWorkingDirectory: String
    private var tabs: [HeadlessTab] = []
    private var activeTabID: String?
    private var nextTabCounter = 1
    private var idleTask: Task<Void, Never>?
    private var onShutdownRequested: (@MainActor () -> Void)?

    public init(
        sessionName: String = "default",
        policy: AgentPolicy = .headlessDefault,
        viewport: ViewportSize = ViewportSize(width: 1280, height: 800),
        headed: Bool = false,
        onShutdownRequested: (@MainActor () -> Void)? = nil
    ) {
        self.sessionName = sessionName
        self.policy = policy
        self.viewport = viewport
        self.isHeaded = headed
        self.onShutdownRequested = onShutdownRequested
        self.dataStore = .nonPersistent()
        self.launchWorkingDirectory = FileManager.default.currentDirectoryPath

        // Ensure AppKit's shared application exists even when instantiated from `swift test`.
        _ = NSApplication.shared

        let rect = NSRect(x: -10_000, y: -10_000, width: viewport.width, height: viewport.height)
        let style: NSWindow.StyleMask = [.titled, .closable, .resizable, .miniaturizable]
        let win = NSWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.title = "Hop Agent (\(sessionName))"
        win.contentView?.wantsLayer = true
        self.window = win

        if headed {
            win.center()
            win.makeKeyAndOrderFront(nil)
        } else {
            // Order the off-screen backing window invisibly so WebKit treats the page as
            // visible (`document.visibilityState === "visible"` and active `requestAnimationFrame`)
            // without showing anything on screen or stealing focus.
            win.alphaValue = 0
            win.ignoresMouseEvents = true
            win.collectionBehavior = [.transient, .ignoresCycle, .stationary]
            win.orderBack(nil)
        }

        _ = createTab(select: true)
        resetIdleTimer()
    }

    public func stop() {
        idleTask?.cancel()
        idleTask = nil
        let existing = tabs
        tabs = []
        activeTabID = nil
        existing.forEach { $0.close() }
        window.orderOut(nil)
    }

    func allowedReadRoot(for fileURL: URL) -> URL? {
        let target = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
        for root in policy.allowedFileRoots {
            let rootURL = URL(fileURLWithPath: root, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
            let rootPath = rootURL.path.hasSuffix("/") ? String(rootURL.path.dropLast()) : rootURL.path
            if target == rootPath || target.hasPrefix(rootPath + "/") {
                return rootURL
            }
        }
        return nil
    }

    private var inFlightRequests = 0

    private func resetIdleTimer() {
        idleTask?.cancel()
        guard policy.idleTimeoutSeconds > 0, inFlightRequests == 0 else { return }
        let seconds = policy.idleTimeoutSeconds
        idleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.inFlightRequests == 0 else { return }
            self.onShutdownRequested?()
        }
    }

    private func makeConfiguration() -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        let controller = WKUserContentController()
        AgentPageDriver.installDebugObserver(on: controller)
        AgentPageDriver.installWebMCPShim(on: controller)
        config.userContentController = controller
        config.applicationNameForUserAgent = Self.safariUserAgentName
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.preferences.isFraudulentWebsiteWarningEnabled = false
        return config
    }

    @discardableResult
    private func createTab(configuration: WKWebViewConfiguration? = nil, select: Bool) -> HeadlessTab? {
        guard tabs.count < policy.maxTabs else { return nil }
        let cfg = configuration ?? makeConfiguration()
        let frame = NSRect(x: 0, y: 0, width: viewport.width, height: viewport.height)
        let webView = WKWebView(frame: frame, configuration: cfg)
        webView.autoresizingMask = [.width, .height]
        webView.isInspectable = false
        Self.disableOcclusionDetection(on: webView)

        let id = "t\(nextTabCounter)"
        nextTabCounter += 1
        let tab = HeadlessTab(id: id, webView: webView, session: self)
        tabs.append(tab)
        if select || activeTabID == nil {
            selectTab(tab)
        }
        return tab
    }

    func openPopupTab(configuration: WKWebViewConfiguration) -> HeadlessTab? {
        createTab(configuration: configuration, select: true)
    }

    private func selectTab(_ tab: HeadlessTab) {
        activeTabID = tab.id
        if let content = window.contentView {
            for sub in content.subviews where sub !== tab.webView {
                sub.removeFromSuperview()
            }
            tab.webView.frame = content.bounds
            if tab.webView.superview !== content {
                content.addSubview(tab.webView)
            }
        }
    }

    func closeTab(id: String) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        let removed = tabs.remove(at: idx)
        removed.close()
        if activeTabID == id {
            if let next = tabs.last {
                selectTab(next)
            } else {
                activeTabID = nil
            }
        }
    }

    private func resolveTab(id: String?) throws -> HeadlessTab {
        if let id, !id.isEmpty {
            guard let tab = tabs.first(where: { $0.id == id }) else {
                throw AgentError.notFound("No tab with id '\(id)'")
            }
            return tab
        }
        if let activeID = activeTabID, let tab = tabs.first(where: { $0.id == activeID }) {
            return tab
        }
        if let first = tabs.first {
            selectTab(first)
            return first
        }
        guard let fresh = createTab(select: true) else {
            throw AgentError.internalError("Unable to create a tab (maxTabs=\(policy.maxTabs) reached)")
        }
        return fresh
    }

    // MARK: - RPC Dispatch

    public func handle(_ request: AgentRequest, peer: PeerIdentity? = nil) async -> AgentResponse {
        inFlightRequests += 1
        idleTask?.cancel()
        defer {
            inFlightRequests = max(0, inFlightRequests - 1)
            resetIdleTimer()
        }
        let params = request.params ?? [:]
        let tabID = params["tab"]?.stringValue

        do {
            let result = try await dispatch(method: request.method, params: params, tabID: tabID)
            return .success(id: request.id, result: result)
        } catch let err as AgentError {
            return .failure(id: request.id, error: err)
        } catch {
            return .failure(id: request.id, error: .internalError(error.localizedDescription))
        }
    }

    private func dispatch(method: String, params: [String: JSONValue], tabID: String?) async throws -> JSONValue {
        switch method {
        case "ping", "status":
            let active = tabs.first(where: { $0.id == activeTabID })
            return .object([
                "protocolVersion": .int(hopAgentProtocolVersion),
                "mode": .string(isHeaded ? "headed" : "headless"),
                "session": .string(sessionName),
                "pid": .int(Int(getpid())),
                "viewport": .object(["width": .int(viewport.width), "height": .int(viewport.height)]),
                "tabCount": .int(tabs.count),
                "activeTab": active.map { (try? JSONValue.fromEncodable($0.info(active: true))) ?? .null } ?? .null,
            ])

        case "tabs":
            let infos = tabs.map { $0.info(active: $0.id == activeTabID) }
            return .object(["tabs": try JSONValue.fromEncodable(infos)])

        case "tab":
            guard let id = params["id"]?.stringValue, !id.isEmpty else {
                throw AgentError.invalidParams("tab requires 'id'")
            }
            let tab = try resolveTab(id: id)
            selectTab(tab)
            return try JSONValue.fromEncodable(tab.info(active: true))

        case "close":
            let target = try resolveTab(id: tabID ?? params["id"]?.stringValue)
            closeTab(id: target.id)
            return .object(["closed": .string(target.id), "remaining": .int(tabs.count)])

        case "open", "goto":
            guard let rawURL = params["url"]?.stringValue, !rawURL.isEmpty else {
                throw AgentError.invalidParams("\(method) requires 'url'")
            }
            let url = try AgentURLParser.parse(rawURL)
            if case .failure(let err) = policy.validateNavigation(url) {
                throw err
            }
            let newTabFlag = params["newTab"]?.boolValue ?? false
            let tab: HeadlessTab
            if method == "open" && newTabFlag {
                guard let created = createTab(select: true) else {
                    throw AgentError.policyBlocked("Tab limit (\(policy.maxTabs)) reached")
                }
                tab = created
            } else {
                tab = try resolveTab(id: tabID)
                selectTab(tab)
            }
            let timeout = clampNavTimeout(params["timeout"]?.doubleValue ?? 30.0)
            let navResult = await tab.navigate(to: url, timeout: timeout)
            switch navResult {
            case .success(let status):
                if (tab.webView.title ?? "").isEmpty {
                    tab.fallbackTitle = await driver.documentTitle(on: tab.webView)
                }
                return .object([
                    "tab": try JSONValue.fromEncodable(tab.info(active: tab.id == activeTabID)),
                    "status": status.map { .int($0) } ?? .null,
                ])
            case .failure(let err):
                throw err
            }

        case "back":
            let tab = try resolveTab(id: tabID)
            let timeout = clampNavTimeout(params["timeout"]?.doubleValue ?? 30.0)
            switch await tab.goBackAndWait(timeout: timeout) {
            case .success:
                if (tab.webView.title ?? "").isEmpty {
                    tab.fallbackTitle = await driver.documentTitle(on: tab.webView)
                }
                return try JSONValue.fromEncodable(tab.info(active: tab.id == activeTabID))
            case .failure(let err): throw err
            }

        case "forward":
            let tab = try resolveTab(id: tabID)
            let timeout = clampNavTimeout(params["timeout"]?.doubleValue ?? 30.0)
            switch await tab.goForwardAndWait(timeout: timeout) {
            case .success:
                if (tab.webView.title ?? "").isEmpty {
                    tab.fallbackTitle = await driver.documentTitle(on: tab.webView)
                }
                return try JSONValue.fromEncodable(tab.info(active: tab.id == activeTabID))
            case .failure(let err): throw err
            }

        case "reload":
            let tab = try resolveTab(id: tabID)
            let timeout = clampNavTimeout(params["timeout"]?.doubleValue ?? 30.0)
            switch await tab.reloadAndWait(timeout: timeout) {
            case .success:
                if (tab.webView.title ?? "").isEmpty {
                    tab.fallbackTitle = await driver.documentTitle(on: tab.webView)
                }
                return try JSONValue.fromEncodable(tab.info(active: tab.id == activeTabID))
            case .failure(let err): throw err
            }

        case "snapshot":
            let tab = try resolveTab(id: tabID)
            let opts = SnapshotOptions(
                interactiveOnly: params["interactiveOnly"]?.boolValue ?? false,
                compact: params["compact"]?.boolValue ?? false,
                selector: params["selector"]?.stringValue,
                maxDepth: params["maxDepth"]?.intValue,
                maxChars: params["maxChars"]?.intValue ?? 40_000
            )
            let snap = try await driver.snapshot(on: tab.webView, options: opts)
            return try JSONValue.fromEncodable(snap)

        case "text":
            let tab = try resolveTab(id: tabID)
            return try await driver.text(
                on: tab.webView,
                reader: params["reader"]?.boolValue ?? false,
                selector: params["selector"]?.stringValue,
                maxChars: params["maxChars"]?.intValue ?? 60_000
            )

        case "screenshot":
            let tab = try resolveTab(id: tabID)
            let outURL: URL
            if let explicit = params["path"]?.stringValue, !explicit.isEmpty {
                switch policy.validateOutputFile(
                    explicit,
                    requiredExtension: "png",
                    restrictToAllowedRoots: true,
                    workingDirectory: launchWorkingDirectory
                ) {
                case .success(let validated): outURL = validated
                case .failure(let err): throw err
                }
            } else {
                let dir = FileManager.default.temporaryDirectory
                outURL = dir.appendingPathComponent("hop-screenshot-\(UUID().uuidString.prefix(8)).png")
            }
            return try await driver.screenshot(
                on: tab.webView,
                to: outURL,
                fullPage: params["fullPage"]?.boolValue ?? false,
                target: params["element"]?.stringValue,
                retina: params["retina"]?.boolValue ?? false
            )

        case "pdf":
            let tab = try resolveTab(id: tabID)
            let mode = params["mode"]?.stringValue ?? "text"
            let outURL: URL?
            if let raw = params["path"]?.stringValue, !raw.isEmpty {
                switch policy.validateOutputFile(
                    raw,
                    requiredExtension: "pdf",
                    restrictToAllowedRoots: true,
                    workingDirectory: launchWorkingDirectory
                ) {
                case .success(let validated): outURL = validated
                case .failure(let err): throw err
                }
            } else {
                outURL = nil
            }
            return try await driver.pdf(on: tab.webView, mode: mode, outputURL: outURL)

        case "console":
            let tab = try resolveTab(id: tabID)
            let entries = try await driver.consoleEntries(
                on: tab.webView,
                level: params["level"]?.stringValue,
                clear: params["clear"]?.boolValue ?? false
            )
            return .object(["entries": try JSONValue.fromEncodable(entries)])

        case "network":
            let tab = try resolveTab(id: tabID)
            let entries = try await driver.networkEntries(
                on: tab.webView,
                failedOnly: params["failedOnly"]?.boolValue ?? false,
                clear: params["clear"]?.boolValue ?? false
            )
            return .object(["entries": try JSONValue.fromEncodable(entries)])

        case "click":
            let tab = try resolveTab(id: tabID)
            guard let target = params["target"]?.stringValue else {
                throw AgentError.invalidParams("click requires 'target'")
            }
            return try await driver.click(
                on: tab.webView,
                target: target,
                button: params["button"]?.stringValue ?? "left",
                clickCount: params["clickCount"]?.intValue ?? 1,
                trusted: params["trusted"]?.boolValue ?? false
            )

        case "hover":
            let tab = try resolveTab(id: tabID)
            guard let target = params["target"]?.stringValue else {
                throw AgentError.invalidParams("hover requires 'target'")
            }
            return try await driver.hover(on: tab.webView, target: target)

        case "fill":
            let tab = try resolveTab(id: tabID)
            guard let target = params["target"]?.stringValue, let value = params["value"]?.stringValue else {
                throw AgentError.invalidParams("fill requires 'target' and 'value'")
            }
            return try await driver.fill(on: tab.webView, target: target, value: value)

        case "type":
            let tab = try resolveTab(id: tabID)
            guard let text = params["text"]?.stringValue else {
                throw AgentError.invalidParams("type requires 'text'")
            }
            return try await driver.typeText(on: tab.webView, text: text)

        case "press":
            let tab = try resolveTab(id: tabID)
            guard let key = params["key"]?.stringValue else {
                throw AgentError.invalidParams("press requires 'key'")
            }
            return try await driver.press(on: tab.webView, key: key, trusted: params["trusted"]?.boolValue ?? false)

        case "select":
            let tab = try resolveTab(id: tabID)
            guard let target = params["target"]?.stringValue, let value = params["value"]?.stringValue else {
                throw AgentError.invalidParams("select requires 'target' and 'value'")
            }
            return try await driver.select(on: tab.webView, target: target, value: value)

        case "check":
            let tab = try resolveTab(id: tabID)
            guard let target = params["target"]?.stringValue else {
                throw AgentError.invalidParams("check requires 'target'")
            }
            return try await driver.check(on: tab.webView, target: target, checked: params["checked"]?.boolValue ?? true)

        case "scroll":
            let tab = try resolveTab(id: tabID)
            return try await driver.scroll(
                on: tab.webView,
                direction: params["direction"]?.stringValue,
                target: params["target"]?.stringValue,
                amount: params["amount"]?.intValue
            )

        case "upload":
            let tab = try resolveTab(id: tabID)
            guard let target = params["target"]?.stringValue, let filePath = params["path"]?.stringValue else {
                throw AgentError.invalidParams("upload requires 'target' and 'path'")
            }
            let fileURL: URL
            switch policy.validateUploadFile(filePath, workingDirectory: launchWorkingDirectory) {
            case .success(let u): fileURL = u
            case .failure(let err): throw err
            }
            tab.pendingUploadURLs = [fileURL]
            tab.uploadConsumed = false
            defer { tab.pendingUploadURLs = nil }
            _ = try await driver.click(on: tab.webView, target: target)
            let deadline = ContinuousClock.now + .milliseconds(800)
            while !tab.uploadConsumed && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
            guard tab.uploadConsumed else {
                throw AgentError.invalidParams("Clicking '\(target)' did not trigger a file upload dialog")
            }
            // Give the page's `change` handler a brief turn to run.
            try? await Task.sleep(for: .milliseconds(50))
            return .object(["uploaded": .string(fileURL.lastPathComponent), "path": .string(fileURL.path)])

        case "dialog":
            let tab = try resolveTab(id: tabID)
            if params["clear"]?.boolValue == true {
                let cleared = tab.dialogHistory.count
                tab.dialogHistory.removeAll()
                return .object(["cleared": .int(cleared)])
            }
            if let actionRaw = params["action"]?.stringValue {
                guard let action = DialogAction(rawValue: actionRaw.lowercased()) else {
                    throw AgentError.invalidParams("dialog action must be 'accept' or 'dismiss'")
                }
                tab.nextDialogRule = DialogRule(action: action, text: params["text"]?.stringValue)
                return .object(["armed": .string(action.rawValue)])
            }
            return .object(["dialogs": try JSONValue.fromEncodable(tab.dialogHistory)])

        case "wait":
            let tab = try resolveTab(id: tabID)
            let kind = params["kind"]?.stringValue ?? "load"
            let value = params["value"]?.stringValue
            let timeout = params["timeout"]?.doubleValue ?? 15.0
            return try await driver.wait(on: tab.webView, kind: kind, value: value, timeoutSeconds: timeout)

        case "eval":
            let tab = try resolveTab(id: tabID)
            guard let expr = params["expression"]?.stringValue else {
                throw AgentError.invalidParams("eval requires 'expression'")
            }
            let value = try await driver.evaluate(on: tab.webView, expression: expr, policy: policy)
            return .object(["value": value])

        case "list_tools":
            let tab = try resolveTab(id: tabID)
            let tools = try await driver.listWebMCPTools(on: tab.webView)
            return .object(["tools": try JSONValue.fromEncodable(tools)])

        case "call_tool":
            let tab = try resolveTab(id: tabID)
            guard let name = params["name"]?.stringValue, !name.isEmpty else {
                throw AgentError.invalidParams("call_tool requires 'name'")
            }
            let args = params["arguments"]?.objectValue ?? [:]
            let timeout = params["timeout"]?.doubleValue ?? 15.0
            return try await driver.callWebMCPTool(on: tab.webView, name: name, arguments: args, timeoutSeconds: timeout)

        case "viewport":
            guard let w = params["width"]?.intValue, let h = params["height"]?.intValue else {
                throw AgentError.invalidParams("viewport requires 'width' and 'height'")
            }
            viewport = ViewportSize(width: w, height: h)
            window.setContentSize(NSSize(width: viewport.width, height: viewport.height))
            if let active = tabs.first(where: { $0.id == activeTabID }) {
                active.webView.frame = NSRect(x: 0, y: 0, width: viewport.width, height: viewport.height)
            }
            return .object(["width": .int(viewport.width), "height": .int(viewport.height)])

        case "show":
            isHeaded = true
            NSApp.setActivationPolicy(.regular)
            window.alphaValue = 1
            window.ignoresMouseEvents = false
            window.collectionBehavior = []
            window.center()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return .object(["shown": .bool(true)])

        case "cookies":
            let action = params["action"]?.stringValue ?? "list"
            let store = dataStore.httpCookieStore
            switch action {
            case "list":
                let cookies = await store.allCookies()
                let list: [JSONValue] = cookies.map { c in
                    .object([
                        "name": .string(c.name),
                        "domain": .string(c.domain),
                        "path": .string(c.path),
                        "secure": .bool(c.isSecure),
                        "httpOnly": .bool(c.isHTTPOnly),
                    ])
                }
                return .object(["cookies": .array(list)])
            case "clear":
                let cookies = await store.allCookies()
                for c in cookies { await store.deleteCookie(c) }
                return .object(["cleared": .int(cookies.count)])
            default:
                throw AgentError.invalidParams("Unknown cookies action '\(action)' (expected list or clear)")
            }

        case "debug":
            if params["status"]?.boolValue == true {
                return .object(["debug": .bool(true), "allowed": .bool(true), "mode": .string("headless")])
            }
            let enabled = params["enabled"]?.boolValue ?? true
            if !enabled {
                throw AgentError.invalidParams("Headless sessions always capture console/network logs; 'debug off' only applies to live Hop sessions")
            }
            return .object(["debug": .bool(true), "allowed": .bool(true), "mode": .string("headless")])

        case "close_session":
            // Shutdown is triggered deterministically by `AgentSocketServer.afterResponseWritten`
            // once the response line has been written to the client socket.
            return .object(["closing": .bool(true), "session": .string(sessionName)])

        default:
            throw AgentError.notFound("Unknown method '\(method)'")
        }
    }

    private static func disableOcclusionDetection(on webView: WKWebView) {
        let set = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        guard webView.responds(to: set) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(webView.method(for: set), to: Setter.self)(webView, set, false)
    }

    private static let safariUserAgentName: String = {
        for place in ["/System/Cryptexes/App/System/Applications/Safari.app", "/Applications/Safari.app"] {
            if let info = NSDictionary(contentsOfFile: place + "/Contents/Info.plist"),
               let version = info["CFBundleShortVersionString"] as? String {
                return "Version/\(version) Safari/605.1.15"
            }
        }
        return "Version/26.0 Safari/605.1.15"
    }()
}
