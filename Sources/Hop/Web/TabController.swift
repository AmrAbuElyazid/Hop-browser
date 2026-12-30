import AppKit
import UniformTypeIdentifiers
import WebKit

/// A tab's link to its web view: it mirrors the page's state onto the tab and
/// answers WebKit's questions (new windows, downloads, dialogs, file pickers).
final class TabController: NSObject, WKNavigationDelegate, WKUIDelegate {
    private weak var tab: BrowserTab?
    private weak var browser: Browser?
    private weak var webView: WKWebView?
    private var observations: [NSKeyValueObservation] = []
    private let audioWatch = AudioWatch()
    /// File names the main frame's responses suggest, by address: a PDF's
    /// name once it's shown. Kept, since a page brought back from history
    /// may come without asking again.
    private var responseNames: [URL: String] = [:]
    /// The main frame's response types, by address, kept the same way: a
    /// JSON page's viewer is attached once it has all arrived.
    private var responseTypes: [URL: String] = [:]
    /// Large JSON responses turned into downloads, by address, until WebKit
    /// hands over the download (see Browser.receiveLargeJSON).
    private var largeJSON: [URL: URLResponse] = [:]
    /// The page's dialogs (alert, confirm, prompt): when the last one went,
    /// how many it has shown, and whether you stopped them. A new page
    /// starts again.
    private var lastDialog = Date.distantPast
    private var dialogsShown = 0
    var dialogsStopped = false
    /// When the page's process last went away, and on which site, to stop
    /// reloading one that keeps crashing.
    private var crashes: [(host: String?, at: Date)] = []
    /// The load Hop started for you last: an address you typed or picked.
    private var asked: WKNavigation?
    /// Where the page on screen last was, as it changes its address without
    /// a load, and the last address it had recorded that way. WebKit's back
    /// list would do for the first, but skips what a script added by itself.
    private var place: URL?
    private var pushed: URL?
    /// The load under way, until its page shows or it ends without one.
    private var loading: WKNavigation?
    /// The http address WebKit is trying over HTTPS, and whether you asked
    /// for it. When that doesn't work it opens the address as it was, as
    /// another load, without saying the first one failed.
    private var triedSecurely: URL?
    private var wasAsked = false
    private var isSecondTry = false

    init(tab: BrowserTab, browser: Browser, webView: WKWebView) {
        self.tab = tab
        self.browser = browser
        self.webView = webView
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        observations = [
            webView.observe(\.title, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.titleChanged(view.title ?? "") }
            },
            webView.observe(\.url, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.settleAddress() }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.tab?.isLoading = view.isLoading }
            },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.tab?.progress = view.estimatedProgress }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.tab?.canGoBack = view.canGoBack }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.tab?.canGoForward = view.canGoForward }
            },
            webView.observe(\.cameraCaptureState, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    guard let self, let tab = self.tab else { return }
                    tab.usingCamera = view.cameraCaptureState == .active
                    MediaCoordinator.shared.settleKeepAwake(for: tab)
                }
            },
            webView.observe(\.microphoneCaptureState, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    guard let self, let tab = self.tab else { return }
                    tab.usingMicrophone = view.microphoneCaptureState == .active
                    MediaCoordinator.shared.settleKeepAwake(for: tab)
                }
            },
            webView.observe(\.fullscreenState, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.fullscreenStateChanged(in: view) }
            },
        ]
        audioWatch.watch(webView) { [weak self] playing in
            guard let self, let tab = self.tab else { return }
            MediaCoordinator.shared.audioChanged(playing, for: tab)
        }
        (webView as? PageView)?.pointerLeft = { [weak self] in
            if self?.tab?.hoveredLink != nil { self?.tab?.hoveredLink = nil }
        }
    }

    private func fullscreenStateChanged(in view: WKWebView) {
        let state = view.fullscreenState
        let active = state != .notInFullscreen
        if tab?.isFullscreen != active { tab?.isFullscreen = active }
        if state == .inFullscreen { FullScreenTitle.follow(view) }
        if state == .notInFullscreen {
            view.superview?.needsLayout = true
            // WebKit can return a page from fullscreen leaving the window
            // itself as first responder so Space/arrows stop reaching the video.
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view, let tab = self.tab, let browser = self.browser,
                      browser.pageTab === tab, let window = view.window,
                      !(window.firstResponder is NSTextView) else { return }
                if let responder = window.firstResponder as? NSView,
                   responder === view || responder.isDescendant(of: view) { return }
                window.makeFirstResponder(view.keyTarget)
            }
        }
    }

    /// Syncs initial audio playback state once `tab.webView` is attached.
    func syncAudio() {
        audioWatch.syncNow()
    }

    func magnificationSettled() {
        guard let tab, let webView, tab.pdfViewer == nil else { return }
        // A pinch magnifies the already zoomed page. WebKit's PDF viewer
        // folds the same gesture into pageZoom itself.
        tab.showZoom(tab.pdfName == nil ? webView.pageZoom * webView.magnification : webView.pageZoom)
    }

    func detach() {
        audioWatch.stop()
        observations.forEach { $0.invalidate() }
        observations = []
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        (webView as? PageView)?.pointerLeft = nil
        tab?.hoveredLink = nil
    }

    private func titleChanged(_ title: String) {
        // The card for a page that couldn't open isn't the page's title: the
        // tab keeps its own, and history its page's.
        if (webView as? PageView)?.failedURL != nil { return }
        // A new page's title can come before word that the page is new.
        settleAddress()
        // A PDF has no title of its own: its file name, as in Safari. JSON too.
        let title = title.isEmpty ? tab?.pdfName ?? tab?.jsonTitle ?? "" : title
        guard let tab, tab.title != title else { return }
        tab.title = title
        if let webView, webView.fullscreenState == .inFullscreen { FullScreenTitle.follow(webView) }
        browser?.titleChanged(tab)
    }

    // MARK: - The address

    /// Hop started a load: its address shows from now on, before it answers.
    func opened(_ navigation: WKNavigation?) { asked = navigation }

    /// Shows the address of the page on screen. `WKWebView.url` is already
    /// the next page's while that one loads, so a page could send itself to
    /// another site's address that never answers, and stay under its name.
    /// Only an address you asked Hop for shows ahead of its page.
    func settleAddress() {
        guard let webView, let tab else { return }
        let page = webView as? PageView
        if page?.isOpening == true { return }
        // Nothing is loading, or it was yours and the page called it off.
        if webView.shownURL == webView.url { asked = nil }
        if asked != nil { return }
        if webView.shownURL == PageError.cardURL, let failed = page?.failedURL {
            // The card for a page that couldn't open.
            urlChanged(failed)
        } else {
            // With no page yet there's nothing to mistake for the next one's,
            // unless the page that opened this window has written in it.
            urlChanged(webView.shownURL ?? (tab.openerWrites ? .blank : webView.url))
        }
    }

    /// What you asked for won't show after all: the address is the page's again.
    private func forgetAsked() {
        asked = nil
        settleAddress()
    }

    private func urlChanged(_ url: URL?) {
        guard let tab, let url, tab.url != url else { return }
        // A card for another address than the page before: not that page's title.
        if (webView as? PageView)?.failedURL != nil { tab.title = "" }
        // A section of the same page is the same article, and no load follows
        // to look for one again. Some sites keep whole pages after the #,
        // though ("#/settings", "#!/settings").
        let isSection = tab.url.map(Self.withoutFragment) == Self.withoutFragment(url)
            && ![tab.url, url].contains { $0?.fragment()?.hasPrefix("/") == true || $0?.fragment()?.hasPrefix("!") == true }
        if !isSection { tab.readerAvailable = false }
        browser?.pageNavigated(tab)
        // Not for a new #part alone: some pages note there how far you've
        // scrolled, and Find scrolls.
        if tab.url.map(Self.withoutFragment) != Self.withoutFragment(url) { browser?.forgetFindAnswer(over: tab.id) }
        let hostChanged = tab.url?.host() != url.host()
        tab.url = url
        if hostChanged { tab.favicon = url.host().flatMap(Favicons.cached) }
        browser?.urlChanged(tab)
    }

    // MARK: - Navigation

    /// Monotonic counter so a superseded main-frame policy decision waking
    /// after `waitForTransientZoom()` can't overwrite a newer navigation's blocker state.
    private var mainFrameDecision = 0
    /// The decision `loading` came from, or the last it was sent on by.
    private var loadingDecision = 0

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        if action.targetFrame?.isMainFrame == true, let browser {
            AutoplayController.apply(browser.settings.autoplay, to: preferences)
        }
        if action.targetFrame?.isMainFrame == true { preferHTTPS(for: action, preferences) }
        let policy = await decidePolicy(for: action, in: webView)
        if policy == .allow, action.targetFrame?.isMainFrame == true {
            mainFrameDecision += 1
            let decision = mainFrameDecision
            if let page = webView as? PageView, !Self.isSameDocumentNavigation(action, from: webView.url) {
                await page.waitForTransientZoom()
                if page.isClosed { return (.cancel, preferences) }
            }
            // The blocker on or off for where the page is going, before it
            // loads (and after any zoom wait so the current page keeps its rules),
            // skipped if a newer navigation already superseded this one.
            if decision == mainFrameDecision, let url = action.request.url, let browser {
                Blocker.shared.tune(webView.configuration.userContentController, on: browser.blocksAds(on: url))
            }
        }
        return (policy, preferences)
    }

    /// HTTPS first, and the address as it was if that doesn't work. Asked for
    /// on https addresses too, or a site that sends those back to http never
    /// opens; one of those that fails still says so. Not for a form: WebKit's
    /// second try leaves out what was filled in. Nor while an agent drives
    /// the tab, as it waits on the load it started; nor on your own network
    /// (see mayHaveHTTPS).
    private func preferHTTPS(for action: WKNavigationAction, _ preferences: WKWebpagePreferences) {
        let url = action.request.url
        isSecondTry = url != nil && url == triedSecurely
        if !isSecondTry { wasAsked = false }
        triedSecurely = nil
        guard action.request.httpMethod == "GET", let tab, let browser,
              browser.liveAgentServer?.shouldSuppressPinPeek(for: tab, in: browser) != true,
              url?.scheme?.lowercased() != "http" || url.map(Self.mayHaveHTTPS) == true else { return }
        preferences.preferredHTTPSNavigationPolicy = .automaticFallbackToHTTP
        if !isSecondTry, url?.scheme?.lowercased() == "http" { triedSecurely = url }
    }

    /// Whether an http address is worth trying over HTTPS: a site on the
    /// internet, at the usual port. A router, or a server at home or at work,
    /// seldom has HTTPS, and one that ignores it takes the whole wait, each
    /// time you open it.
    static func mayHaveHTTPS(_ url: URL) -> Bool {
        guard let host = url.host()?.lowercased() else { return false }
        #if DEBUG
        if host == hostWithHTTPS { return true }
        #endif
        guard url.port == nil || url.port == 80 else { return false }
        let names = host.split(separator: ".")
        guard names.count > 1, let last = names.last else { return false }
        return !["localhost", "local", "lan", "internal"].contains(last) && names.suffix(2) != ["home", "arpa"]
    }

    #if DEBUG
    /// Tests: this name stands for a site on the internet, whatever its port.
    static var hostWithHTTPS: String?
    #endif

    private func decidePolicy(for action: WKNavigationAction, in webView: WKWebView) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return action.shouldPerformDownload ? .download : .allow }
        let isMainFrame = action.targetFrame?.isMainFrame ?? true
        // Hop's own card for a page that couldn't open.
        if isMainFrame, url == PageError.cardURL, (webView as? PageView)?.showingError == true { return .allow }
        // A download asks its address for the file like any link, so an
        // agent's limits come first for it too.
        if let tab, let browser,
           let verdict = browser.liveAgentServer?.policyForNavigation(url: url, isMainFrame: isMainFrame,
                                                                      isDownload: action.shouldPerformDownload, tab: tab, in: browser) {
            if case .failure = verdict { return .cancel }
        }
        let asker = Self.asker(of: action)
        tab?.downloads.asks(for: url, from: asker)
        // A tab a click opened came with that click, and no other.
        if let tab, !tab.followsLink {
            if Self.madeByYou(action) { tab.downloads.acted(in: asker) }
            if isMainFrame, action.navigationType == .backForward { tab.downloads.wentBack() }
        }
        if action.shouldPerformDownload { return .download }
        let scheme = url.scheme?.lowercased() ?? ""
        let clicked = action.navigationType == .linkActivated

        if clicked, scheme == "http" || scheme == "https", let tab, let browser {
            let click = LinkClick(buttons: action.buttonNumber, flags: action.modifierFlags)
            // The click is cancelled and the link opened again elsewhere: with
            // the Referer WebKit gave it, by the page's referrer policy.
            let referer = action.request.value(forHTTPHeaderField: "Referer")
            switch click {
            case .backgroundTab, .foregroundTab:
                browser.openInNewTab(url, from: tab, background: click == .backgroundTab, referer: referer)
                return .cancel
            case .split:
                // ⌥-click opens the link in split view beside the current pane (Arc's behavior).
                // In Little Hop there's no split view, so open as a tab.
                if browser.littleTabs[tab.id] != nil {
                    browser.openInNewTab(url, from: tab, background: false, referer: referer)
                } else if browser.peek === tab {
                    browser.closePeek()
                    browser.openNewTabInSplit(url, referer: referer).follow(from: tab)
                } else {
                    browser.openNewTabInSplit(url, beside: tab, referer: referer).follow(from: tab)
                }
                return .cancel
            case .peek, .plain:
                // ⇧-click, or a pinned tab's link to another site: Peek.
                // Not from a frame, a peek or a Little Hop window, nor while an unpaused agent drives this tab.
                let suppressPinPeek = browser.liveAgentServer?.shouldSuppressPinPeek(for: tab, in: browser) == true
                if action.targetFrame?.isMainFrame ?? true, browser.peek !== tab,
                   !browser.littleTabs.values.contains(where: { $0 === tab }),
                   click == .peek || (!suppressPinPeek && browser.peeksFromPin(url, in: tab, on: webView.url)) {
                    browser.peek(url, from: tab, referer: referer)
                    return .cancel
                }
            }
        }
        if ["http", "https", "about", "blob", "data", "file"].contains(scheme) {
            return .allow
        }

        // A link to another app. Only the page itself may ask, never a frame inside it,
        // and never while an unpaused agent drives this tab.
        if isMainFrame, !(tab.flatMap({ t in browser.flatMap { $0.liveAgentServer?.shouldSuppressPinPeek(for: t, in: $0) } }) ?? false) {
            ExternalLinks.offer(url, from: webView, clicked: clicked && Self.madeByYou(action))
        }
        return .cancel
    }

    /// Whether a window a page opens can reach the page back: `window.open`'s
    /// can, a link's to a new tab can't. WebKit says so only outside its
    /// public interface; asked for before use, and taken as `unknown` without it.
    private static func hasOpener(_ action: WKNavigationAction, unknown: Bool = false) -> Bool {
        guard action.responds(to: NSSelectorFromString("_hasOpener")) else { return unknown }
        return (action.value(forKey: "_hasOpener") as? Bool) ?? unknown
    }

    /// Whether a link was followed because of something you did, not a
    /// page's script clicking it. WebKit says so only outside its public
    /// interface; asked for before use, and taken as no without it.
    private static func madeByYou(_ action: WKNavigationAction) -> Bool {
        guard action.responds(to: NSSelectorFromString("_isUserInitiated")) else { return false }
        return (action.value(forKey: "_isUserInitiated") as? Bool) ?? false
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let source = response.response.url.flatMap { tab?.downloads.answered($0, isPage: response.isForMainFrame) }
        let policy = await decidePolicy(for: response, in: webView)
        if policy == .download, let source { tab?.downloads.brings(source) }
        return policy
    }

    private func decidePolicy(for response: WKNavigationResponse, in webView: WKWebView) async -> WKNavigationResponsePolicy {
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse, let tab, let browser {
            browser.liveAgentServer?.didReceiveHTTPStatus(http.statusCode, tab: tab, in: browser)
        }
        // A file sent to be saved is saved, JSON or not, whichever frame it
        // arrives in. Sites such as Google Docs and Sheets export through a
        // hidden frame, where a CSV or PDF would otherwise show out of sight.
        if let http = response.response as? HTTPURLResponse,
           let disposition = http.value(forHTTPHeaderField: "Content-Disposition"),
           disposition.lowercased().hasPrefix("attachment") {
            return .download
        }
        // Only what's shown: an export can answer at its page's own address,
        // and the page stays.
        if response.isForMainFrame, response.canShowMIMEType, let url = response.response.url.map(Self.withoutFragment) {
            if responseNames.count > 50 { responseNames = [:] }
            responseNames[url] = response.response.suggestedFilename
            if responseTypes.count > 50 { responseTypes = [:] }
            responseTypes[url] = response.response.mimeType
        }
        // JSON too large for WebKit to show as text goes to Hop's viewer
        // without passing through the page: to disk as it arrives (the same
        // response, so nothing is asked for twice), or read where it is.
        if response.isForMainFrame, let browser, browser.settings.jsonViewer, let tab, let url = response.response.url,
           JSONViewerModel.isLarge(response.response) {
            // Too large even for the viewer: a download like any other.
            if !url.isFileURL, response.response.expectedContentLength > JSONViewerModel.maxLargeBytes { return .download }
            if url.isFileURL {
                let original = response.response
                DispatchQueue.main.async { [weak browser, weak tab, weak webView] in
                    guard let browser, let tab, let webView else { return }
                    browser.openLargeJSON(file: url, response: original, in: tab, webView: webView)
                }
                return .cancel
            }
            if largeJSON.count > 10 { largeJSON = [:] }
            largeJSON[url] = response.response
            return .download
        }
        if !response.canShowMIMEType { return .download }
        // The page WebKit shows now is the response, not a large file's stand-in.
        if response.isForMainFrame, !JSONViewerModel.isStandIn(response.response), let tab,
           let url = response.response.url.map(Self.withoutFragment),
           tab.standInJSON.remove(url) != nil, tab.keptJSON?.sourceURL.map(Self.withoutFragment) == url {
            tab.keptJSON = nil
        }
        if response.isForMainFrame, let page = webView as? PageView {
            await page.waitForTransientZoom()
            if page.isClosed { return .cancel }
        }
        return .allow
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        track(download, from: navigationAction.request.url.map { .init(url: $0, host: Self.asker(of: navigationAction)) })
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        if let url = navigationResponse.response.url, let response = largeJSON.removeValue(forKey: url), let tab, let browser {
            browser.receiveLargeJSON(download, response: response, in: tab, webView: webView)
            return
        }
        track(download, from: navigationResponse.response.url.flatMap { tab?.downloads.file(at: $0) })
    }

    /// A download of yours starts; one a page started by itself asks first.
    private func track(_ download: WKDownload, from source: DownloadGate.Source?) {
        guard let tab, let browser else { return }
        let forLink = tab.followsLink
        var source = source ?? .init(url: download.originalRequest?.url ?? URL(string: "about:blank")!, host: "")
        // A tab a click opened, for an address Hop loads: its page asked.
        if forLink, source.host.isEmpty, let opener = tab.opener { source.host = opener.downloads.host }
        let host = source.host
        // An agent's isn't saved if you'd be asked where over a tab you've taken back.
        if browser.downloads.location == .ask, browser.liveAgentServer?.couldCoverYours(tab, in: browser) == true {
            browser.downloads.track(download) { _ in false }
            return closeIfOnlyForDownload()
        }
        // An agent driving the tab has limits of its own.
        if tab.downloads.takes(source, forLink: forLink)
            || browser.downloadsAnswer(for: host, in: tab) == true
            || browser.liveAgentServer?.shouldSuppressPinPeek(for: tab, in: browser) == true {
            browser.downloads.track(download)
        } else {
            // A tab opened for the file goes: the page that opened it asks.
            let asker = forLink ? tab.opener ?? tab : tab
            browser.downloads.track(download) { [weak browser, weak asker] name in
                guard let browser, let asker else { return false }
                return await browser.mayDownload(name, for: host, in: asker)
            }
        }
        closeIfOnlyForDownload()
    }

    /// The host a page is from: a page made in one (`blob:`) is from there too.
    private static func host(of webView: WKWebView) -> String {
        guard let url = webView.url else { return "" }
        if url.scheme == "blob" { return URL(string: String(url.absoluteString.dropFirst("blob:".count)))?.host() ?? "" }
        return url.host() ?? ""
    }

    /// The host of the frame behind what a page does, which WebKit may not
    /// give (so not asked for as something that's always there).
    private static func asker(of action: WKNavigationAction) -> String {
        (action.value(forKey: "sourceFrame") as? WKFrameInfo)?.securityOrigin.host ?? ""
    }

    /// A tab, pane or peek opened to follow a link that turned out to be a
    /// file goes, as in other browsers: nothing would ever show in it, and
    /// the download card says where the file went. The download carries on
    /// without it. Not from inside WebKit's call.
    private func closeIfOnlyForDownload() {
        guard let tab, tab.followsLink, let browser else { return }
        tab.followsLink = false
        DispatchQueue.main.async { [weak browser, weak tab] in
            guard let browser, let tab else { return }
            browser.close(tab, remembering: false)
        }
    }

    /// Whether a response WebKit shows is a file as it is, not a web page.
    /// Video and audio aren't: WebKit doesn't keep the whole file.
    static func isFile(mimeType: String?) -> Bool {
        guard let type = mimeType?.lowercased(), type != "text/html", type != "application/xhtml+xml" else { return false }
        return type.hasPrefix("text/") || type.hasPrefix("image/") || type.hasSuffix("+xml") || type.hasSuffix("javascript")
            || JSONViewerModel.isJSON(mimeType: type) || UTType(mimeType: type)?.conforms(to: .text) == true
    }

    /// The same document wherever in it you are ("#page=3").
    static func withoutFragment(_ url: URL) -> URL {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.fragment = nil
        return parts?.url ?? url
    }

    /// Fragment-only jumps within the current document can't swap processes.
    /// Back/forward is excluded because history entries with matching URLs
    /// minus fragment can still restore a separate document from bfcache.
    static func isSameDocumentNavigation(from current: URL?, to target: URL?,
                                         navigationType: WKNavigationType, httpMethod: String?) -> Bool {
        guard let current, let target,
              current != target,
              current.fragment != nil || target.fragment != nil,
              navigationType != .reload,
              navigationType != .formSubmitted,
              navigationType != .backForward,
              (httpMethod ?? "GET").uppercased() == "GET" else { return false }
        return withoutFragment(current) == withoutFragment(target)
    }

    private static func isSameDocumentNavigation(_ action: WKNavigationAction, from current: URL?) -> Bool {
        isSameDocumentNavigation(from: current, to: action.request.url,
                                 navigationType: action.navigationType, httpMethod: action.request.httpMethod)
    }

    /// The download button on WebKit's PDF bar, which hands the file over
    /// whole, through a method outside WebKit's public interface;
    /// unanswered, the button does nothing.
    @objc(_webView:saveDataToFile:suggestedFilename:mimeType:originatingURL:)
    func saveData(_ webView: WKWebView, data: Data, suggestedFilename: String, mimeType: String?, originatingURL: URL?) {
        // A private window's leaves no address behind in macOS's record of downloads.
        browser?.downloads.save(data, named: suggestedFilename, from: browser?.isPrivate == true ? nil : originatingURL,
                                over: webView.window)
    }

    /// "Download Linked File" and "Download Image" from the right-click
    /// menu. WebKit hands these over only through this method, outside its
    /// public interface; unanswered, they never start.
    @objc(_webView:contextMenuDidCreateDownload:)
    func contextMenuDidCreate(_ webView: WKWebView, download: WKDownload) {
        browser?.downloads.track(download)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        dialogsShown = 0
        dialogsStopped = false
        place = webView.shownURL
        pushed = nil
        loading = nil
        tab?.downloads.showed(host: Self.host(of: webView), navigation, forLink: tab?.followsLink == true)
        tab?.followsLink = false
        // The card for a page that couldn't open (its address is the failed
        // one), or a page again: one that came first takes over.
        if let page = webView as? PageView {
            if !(page.showingError && page.failedURL != nil && webView.url == page.failedURL) { page.failedURL = nil }
            page.showingError = false
        }
        if navigation === asked { asked = nil }
        triedSecurely = nil
        settleAddress()
        let wasJSON = tab?.jsonTitle != nil
        let suggested = webView.url.map(Self.withoutFragment).flatMap { responseNames[$0] }
        let pdf = PDFPages.isShowingPDF(webView) ? PDFPages.fileName(suggested, url: webView.url) : nil
        (webView as? PageView)?.showsPDF = pdf != nil
        let wasPDF = tab?.pdfName != nil
        tab?.pdfName = pdf
        tab?.pdfLoaded = false
        tab?.pdfLoadGeneration += 1
        (webView as? PageView)?.pdfViewer = nil
        tab?.pdfViewer = nil
        let url = webView.url.map(Self.withoutFragment)
        let type = url.flatMap { responseTypes[$0] }
        if let tab {
            tab.jsonLoadGeneration += 1
            tab.jsonViewer = nil
            (webView as? PageView)?.jsonViewer = nil
            let name = JSONViewerModel.fileName(suggested, url: webView.url)
            // A large file's stand-in is JSON, whatever is remembered of its type.
            let standIn = url.map(tab.standInJSON.contains) == true
            tab.jsonCandidate = standIn || JSONViewerModel.isJSON(mimeType: type) ? .json(fileName: name)
                : JSONViewerModel.mightBeJSON(mimeType: type) ? .maybe(fileName: name) : nil
            // Nor is a stand-in, or the card for a page that couldn't open, a file.
            let isFile = pdf == nil && !standIn && (webView as? PageView)?.failedURL == nil && Self.isFile(mimeType: type)
            tab.fileName = isFile ? DownloadDelegate.safeName(suggested ?? webView.url?.lastPathComponent ?? "") : nil
            tab.fileLoaded = false
            // A large one's load carries on into the page standing in for
            // it, and only that: not another page, a page that answered
            // at its address after all, or the card for one that couldn't open.
            if let load = tab.jsonLoad, load.url != url || !standIn || (webView as? PageView)?.failedURL != nil {
                browser?.cancelLargeJSON(in: tab)
            }
        }
        // Its title is its name, until a page after it has its own.
        if pdf != nil || wasPDF || wasJSON || tab?.jsonTitle != nil { titleChanged(webView.title ?? "") }
        // A PDF zooms itself (see Browser.zoom); a site's zoom is for its pages.
        if pdf == nil { browser?.applySiteZoom(webView, url: webView.url) }
        // Whatever the address, a new page means its article in Reader, its
        // source and its translation are gone. Restore any page brought back
        // from WebKit's back/forward cache (a no-op on fresh pages).
        guard let tab, let browser else { return }
        browser.liveAgentServer?.didCommitNavigation(tab: tab, in: browser, navigation: navigation)
        tab.interactionStateDirty = true
        let clearedSession = KeptSession.committed(for: tab.id, in: browser.windowID, url: webView.url)
        let clearedPlace = KeptPlace.committed(for: tab.id, in: browser.windowID, url: webView.url)
        if clearedSession || clearedPlace {
            Blocker.shared.setWakeScripts([], on: webView.configuration.userContentController)
        }
        SessionCookies.activity(in: webView.configuration.websiteDataStore)
        MediaCoordinator.shared.pageNavigated(tab)
        if tab.isMuted { PageMuter.set(true, on: webView) }
        browser.closePageViews(of: tab)
        browser.forgetFindAnswer(over: tab.id)
        browser.dropQuestion(for: tab)
        if tab.hoveredLink != nil { tab.hoveredLink = nil }
        if tab.zoomPercent != nil { tab.zoomPercent = nil }
        browser.endTranslation(of: tab)
        Task { await PageTranslation.restore(webView) }
    }

    /// A page that couldn't open says why, instead of staying blank.
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if isSecondTry, wasAsked, navigation !== asked {
            // The address you asked for, without HTTPS: still yours.
            asked = navigation
            tab?.downloads.triesAgain(navigation)
            // WebKit went back to the page's address in between.
            urlChanged(webView.url)
        }
        isSecondTry = false
        wasAsked = navigation === asked
        tab?.downloads.started(navigation)
        loading = navigation
        loadingDecision = mainFrameDecision
        // Another load took the place of the one you asked for.
        if navigation !== asked { forgetAsked() }
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        if navigation === loading { loadingDecision = mainFrameDecision }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if let tab, let browser { browser.liveAgentServer?.didFailNavigation(tab: tab, in: browser, navigation: navigation, error: error, isProvisional: true) }
        if navigation === loading {
            loading = nil
            // The page stays (the link was a file, say), so the blocker is
            // its site's again, unless it's set for the next page already.
            if loadingDecision == mainFrameDecision, let shown = webView.shownURL, let browser {
                Blocker.shared.tune(webView.configuration.userContentController, on: browser.blocksAds(on: shown))
            }
        }
        // Stopped, or failed for good: a page going there later is the page's doing.
        triedSecurely = nil
        isSecondTry = false
        defer { if navigation == nil || navigation === asked { forgetAsked() } }
        guard PageError.shouldShow(error) else { return }
        PageError.show(.failed(error), for: PageError.failingURL(error) ?? webView.url ?? tab?.url, in: webView)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if let tab, let browser { browser.liveAgentServer?.didFailNavigation(tab: tab, in: browser, navigation: navigation, error: error, isProvisional: false) }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let tab, let browser { browser.liveAgentServer?.didFinishNavigation(tab: tab, in: browser, navigation: navigation) }
        // The card for a page that couldn't open isn't a visit.
        if (webView as? PageView)?.failedURL != nil { return }
        tab?.fileLoaded = true
        if let tab, tab.pdfName != nil {
            tab.pdfLoaded = true
            browser?.attachPDFViewerIfNeeded(to: tab, in: webView)
        }
        if let tab, tab.jsonCandidate != nil, tab.jsonLoad == nil {
            browser?.attachJSONViewerIfNeeded(to: tab, in: webView)
        }
        if let tab, tab.jsonLoad != nil { browser?.mountLargeJSONIfReady(in: tab) }
        if let tab {
            tab.interactionStateDirty = true
            tab.wakeCoverTask?.cancel()
            tab.wakeCoverTask = nil
            if tab.wakePicture != nil { tab.wakePicture = nil }
            SessionCookies.pageFinished(in: webView.configuration.websiteDataStore)
            browser?.didFinishLoading(tab, in: webView, recorded: pushed)
        }
    }

    /// The page changed its address without a load, as single-page sites do
    /// to go from one of their pages to the next. WebKit says so only through
    /// this method, outside its public interface; unanswered, those pages
    /// aren't in the history. Only a new step in the tab's history (type 1,
    /// `pushState`) is a visit: maps and searches replace theirs as you go.
    @objc(_webView:navigation:didSameDocumentNavigation:)
    func movedWithinPage(_ webView: WKWebView, navigation: WKNavigation?, type: Int) {
        guard let tab, let url = webView.shownURL else { return }
        let previous = place
        place = url
        // A section of the page, or a step without an address of its own.
        guard type == 1, previous.flatMap(HistoryStore.key) != HistoryStore.key(url) else { return }
        pushed = url
        browser?.didPushPage(tab, url: url)
    }

    /// The page's process went away: macOS took it back to free memory, or
    /// it crashed. A page out of sight goes to sleep, to load again when you
    /// go back to it; one on screen reloads, unless it keeps crashing (even
    /// if it loads each time), when it says so (and Reload tries again).
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if let tab { browser?.endTranslation(of: tab) }
        let now = Date.now
        let host = (webView.url ?? tab?.url)?.host()
        crashes = crashes.filter { $0.host == host && now.timeIntervalSince($0.at) < 60 } + [(host, now)]
        guard let tab, let browser else { return }
        browser.dropQuestion(for: tab)
        guard browser.visiblePageIDs.contains(tab.id) || FloatWindow.shared.holds(webView) else {
            // Not from inside WebKit's own call.
            DispatchQueue.main.async { [weak browser, weak tab] in
                guard let browser, let tab, tab.webView === webView else { return }
                browser.sleep(tab)
            }
            return
        }
        if crashes.count > 2 {
            PageError.show(.crashed, for: webView.url ?? tab.url, in: webView)
        } else {
            Browser.reload(webView, of: tab)
        }
    }

    // MARK: - Camera and microphone

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        guard let tab, let browser else { return .deny }
        return await browser.askForCapture(type, host: origin.host, tab: tab, in: webView)
    }

    // MARK: - The link under the pointer

    /// WebKit saying what's under the pointer as it moves over the page:
    /// a link's address goes in the status pill (see LinkStatus). Outside
    /// WebKit's public interface on the Mac; unanswered, no pill shows.
    @objc(_webView:mouseDidMoveOverElement:withFlags:userInfo:)
    func pointerMoved(_ webView: WKWebView, over element: NSObject?, flags: NSEvent.ModifierFlags, userInfo: Any?) {
        guard let tab else { return }
        let key = "absoluteLinkURL"
        var link: HoveredLink?
        if let element, element.responds(to: NSSelectorFromString(key)), let url = element.value(forKey: key) as? URL,
           url.scheme?.lowercased() != "javascript" {
            link = HoveredLink(url: url, trailing: Self.pointerInStatusCorner(of: webView))
        }
        if tab.hoveredLink != link { tab.hoveredLink = link }
    }

    /// The pointer is where the pill would sit, in the page's bottom left.
    private static func pointerInStatusCorner(of webView: WKWebView) -> Bool {
        guard let window = webView.window else { return false }
        let point = webView.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let fromBottom = webView.isFlipped ? webView.bounds.height - point.y : point.y
        return fromBottom >= 0 && fromBottom < 44 && point.x >= 0 && point.x < max(webView.bounds.width * 0.6, 120)
    }

    // MARK: - Location

    /// A page asking where you are. WebKit asks this through a method that
    /// isn't public on the Mac; unanswered, every page is refused. Only the
    /// page in front may ask, for itself (not a frame from another site).
    @objc(_webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:)
    func askedForLocation(_ webView: WKWebView, origin: WKSecurityOrigin, frame: WKFrameInfo,
                          decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        // The page's own site: never a frame from another one.
        let page = webView.shownURL
        let defaultPort = page?.scheme?.lowercased() == "https" ? 443 : 80
        guard let tab, let browser, origin.host.lowercased() == (page?.host()?.lowercased() ?? ""),
              origin.protocol.lowercased() == (page?.scheme?.lowercased() ?? ""),
              (origin.port == 0 ? defaultPort : origin.port) == (page?.port ?? defaultPort) else {
            return decisionHandler(.deny)
        }
        Task { decisionHandler(await browser.askForLocation(host: origin.host, tab: tab, in: webView)) }
    }

    // MARK: - Page commands and printing

    /// A command picked from the page's right-click menu, for this page.
    func perform(_ command: PageView.PageCommand) {
        guard let browser, let tab, let webView else { return }
        switch command {
        case .savePage: browser.savePage(tab)
        case .print: browser.printPage(webView, title: tab.displayTitle)
        case .cast: browser.cast(tab)
        case .translate: browser.toggleTranslation(for: tab)
        case .viewSource: browser.toggleSource(for: tab)
        }
    }

    var isTranslated: Bool { tab?.translation != nil }

    var searchEngine: SearchEngine { browser?.settings.searchEngine ?? .google }

    /// Text picked on the page, searched for in a new tab in front, as a
    /// link opened with ⇧⌘ is: in the page's space, and private in a
    /// private window.
    func search(_ text: String) {
        guard let browser, let tab, let url = browser.settings.searchEngine.url(for: text) else { return }
        browser.openInNewTab(url, from: tab, background: false, picked: true)
    }

    /// A page's own Print button (`window.print()`). WebKit asks this through
    /// a method that isn't public on the Mac; unanswered, nothing happens.
    /// The page waits, as in Safari, until printing is over (it may undo
    /// what it set up for printing as soon as print() returns), and the
    /// frame that asked is what prints. Only a page you can see may ask: not
    /// one in a minimized window, or under Reader, Source or a peek.
    @objc(_webView:printFrame:pdfFirstPageSize:completionHandler:)
    func askedToPrint(_ webView: WKWebView, frame: AnyObject, pdfFirstPageSize: CGSize, completionHandler: @escaping () -> Void) {
        guard let browser, let tab, let window = webView.window, window.isVisible, !window.isMiniaturized,
              !webView.isHiddenOrHasHiddenAncestor, browser.isShowing(tab) || browser.littleTabs[tab.id] != nil,
              !browser.isCovered(tab) else { return completionHandler() }
        // Once WebKit's call has returned, not inside it.
        DispatchQueue.main.async { browser.printPage(webView, title: tab.displayTitle, frame: frame, done: completionHandler) }
    }

    // MARK: - Windows and dialogs

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let tab, let browser else { return nil }
        let url = action.request.url
        if browser.liveAgentServer?.allowPopup(url: url, opener: tab, in: browser) == false {
            return nil
        }
        let agentDriven = browser.liveAgentServer?.shouldSuppressPinPeek(for: tab, in: browser) == true
        // With javaScriptCanOpenWindowsAutomatically off (WebFactory), WebKit
        // only asks for a window after a click, so this is someone's choice.
        // It opens as a tab, unless the right-click menu said otherwise (see PageView).
        let picked = (webView as? PageView)?.takeMenuOpen()
        if let url, picked == .privateWindow || (picked == .window && browser.isPrivate) {
            // A private window keeps its pages in a store of its own, so the
            // link loads afresh there, without this page as its opener.
            browser.openPrivateWindow(url)
            return nil
        }
        // "Open Link in New Window": another main window, the link in a tab of
        // its own there, in the same space (so it's signed in as this page is).
        if picked == .window, let url {
            browser.openNewWindow(with: url, in: tab.spaceID)
            return nil
        }
        // The click is the frame's that opens it, or one the page's view never saw.
        if picked == nil, !tab.followsLink, Self.madeByYou(action) { tab.downloads.acted(in: Self.asker(of: action)) }
        let openers = !Self.hasOpener(action, unknown: true) ? nil
            : [(action.value(forKey: "sourceFrame") as? WKFrameInfo)?.request.url, webView.shownAddress, tab.url].compactMap { $0 } + tab.writers
        // A pinned tab's link that opens a window, to another site: Peek, as a plain link would.
        if !agentDriven, picked == nil, let url, browser.peeksFromPin(url, in: tab, on: webView.url) {
            let popup = browser.peekPopup(configuration, from: tab, url: url)
            if let openers { browser.peek?.startBlank(openedBy: openers) }
            return popup
        }
        // Its own scripts and blocker, so tuning it for its site leaves its opener's alone.
        configuration.userContentController = WebFactory.makeContentController(browser: browser)
        Blocker.shared.tune(configuration.userContentController, on: browser.blocksAds(on: url))
        let popup = WebFactory.prepare(PageView(frame: .zero, configuration: configuration))
        if picked == .split, browser.littleTabs[tab.id] == nil {
            let adopted = browser.adoptInSplit(popup, openedBy: tab, url: url, picked: true)
            if let openers { adopted.startBlank(openedBy: openers) }
            browser.liveAgentServer?.didAdoptPopup(adopted, opener: tab, in: browser)
            return popup
        }
        let openInBackground = picked == .backgroundTab
            || action.modifierFlags.contains(.command)
            || (agentDriven && tab.spaceID != browser.currentSpaceID)
            || browser.liveAgentServer?.couldCoverYours(tab, in: browser) == true
        // A peek whose page can hear back from the window (to sign in, say)
        // stays, as a tab. Otherwise one that comes in front closes it, but
        // not from inside WebKit's call: its page is the one asking.
        if browser.peek === tab, picked == nil {
            if Self.hasOpener(action) { browser.keepPeek() } else if !openInBackground { browser.closePeek(later: true) }
        }
        let adopted = browser.adopt(popup, openedBy: tab, url: url, background: openInBackground, picked: picked != nil)
        if let openers { adopted.startBlank(openedBy: openers) }
        browser.liveAgentServer?.didAdoptPopup(adopted, opener: tab, in: browser)
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard let tab, let browser else { return }
        if tab.ignoringClose != nil { return }
        if tab.closing != nil { browser.pageMayGo(tab) } else { browser.close(tab) }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        if let tab, let browser,
           browser.liveAgentServer?.handleDialog(kind: "alert", message: message, defaultText: nil, tab: tab, in: browser) != nil {
            return
        }
        let alert = Self.alert(from: frame, message)
        alert.addButton(withTitle: "OK")
        _ = await present(alert, over: webView)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        if let tab, let browser,
           let reply = browser.liveAgentServer?.handleDialog(kind: "confirm", message: message, defaultText: nil, tab: tab, in: browser) {
            return reply.accepted
        }
        let alert = Self.alert(from: frame, message)
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        return await present(alert, over: webView) == .alertFirstButtonReturn
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
        if let tab, let browser,
           let reply = browser.liveAgentServer?.handleDialog(kind: "prompt", message: prompt, defaultText: defaultText, tab: tab, in: browser) {
            return reply.accepted ? reply.text : nil
        }
        let alert = Self.alert(from: frame, prompt)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = defaultText ?? ""
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        return await present(alert, over: webView) == .alertFirstButtonReturn ? field.stringValue : nil
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        if let tab, let browser, let urls = browser.liveAgentServer?.consumePendingUpload(for: tab, in: browser) {
            return urls
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        // Only for a page you're looking at: one in the background can't stop the app.
        guard let window = Self.windowToAsk(over: webView) else { return nil }
        tab?.showingDialog = true
        tab?.dialog = panel
        defer { tab?.showingDialog = false }
        return await panel.beginSheetModal(for: window) == .OK ? panel.urls : nil
    }

    private static func alert(from frame: WKFrameInfo, _ text: String) -> NSAlert {
        let alert = NSAlert()
        let host = frame.securityOrigin.host
        alert.messageText = host.isEmpty ? "This page says" : "\(host) says"
        alert.informativeText = text
        return alert
    }

    /// The window a page may ask something over: only one you can see it in
    /// (not a tab in the background, nor one kept out of sight in the window
    /// while its inspector is open or its video may float, nor a minimized
    /// window), with nothing else asking. Otherwise its question gets no
    /// answer, as if dismissed, and can't stop the app.
    static func windowToAsk(over webView: WKWebView) -> NSWindow? {
        guard let window = webView.window, !(window is FloatPanel), window.isVisible, !window.isMiniaturized,
              window.attachedSheet == nil, !webView.isHiddenOrHasHiddenAncestor,
              webView.alphaValue > 0, (webView.superview?.alphaValue ?? 1) > 0 else { return nil }
        return window
    }

    /// A page's dialog, over its window (see windowToAsk). None once you've
    /// stopped its dialogs: from the second one in a row, the dialog offers to.
    private func present(_ alert: NSAlert, over webView: WKWebView) async -> NSApplication.ModalResponse? {
        guard !dialogsStopped, let window = Self.windowToAsk(over: webView) else { return nil }
        tab?.showingDialog = true
        tab?.dialog = alert.window
        defer { tab?.showingDialog = false }
        if dialogsShown > 0, Date.now.timeIntervalSince(lastDialog) < 10 {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Don’t let this page show more dialogs"
        }
        dialogsShown += 1
        let response = await alert.beginSheetModal(for: window)
        lastDialog = .now
        if alert.suppressionButton?.state == .on { dialogsStopped = true }
        return response
    }

    /// A page asking before it's left ("Leave site?"), as Safari does: only
    /// one you've interacted with, which WebKit sees to. WebKit asks this
    /// through a method that isn't public on the Mac; unanswered, pages are
    /// left without asking.
    @objc(_webView:runBeforeUnloadConfirmPanelWithMessage:initiatedByFrame:completionHandler:)
    func askBeforeLeaving(_ webView: WKWebView, message: String, frame: WKFrameInfo,
                          completionHandler: @escaping (Bool) -> Void) {
        let closes = tab?.closing != nil
        let completionHandler = { [weak self] (leaves: Bool) in
            completionHandler(leaves)
            // Staying: WebKit doesn't say that an address you typed is off.
            if !leaves, !closes { self?.forgetAsked() }
        }
        if tab?.ignoringClose != nil { return completionHandler(false) }
        if let tab, let browser,
           let reply = browser.liveAgentServer?.handleDialog(kind: "beforeunload", message: message, defaultText: nil, tab: tab, in: browser) {
            completionHandler(reply.accepted)
            browser.answerClose(tab, reply.accepted)
            return
        }
        // An agent's own command to leave or close it: the page stays.
        if let tab, let browser, tab.closing?.isForAgent ?? browser.liveAgentServer?.pageAsks(tab, in: browser) ?? false {
            // (Settled before the page goes on, and may ask again.)
            if closes { browser.answerClose(tab, false) }
            completionHandler(false)
            if !closes { settleAfterStaying(webView) }
            return
        }
        // Something else leaves it, perhaps an agent's click: you're asked,
        // even with its dialogs stopped, or it stays.
        let mustAsk = tab?.usedByAgent == true && !closes
        guard mustAsk || !dialogsStopped else { return completionHandler(true) }
        guard let tab, let browser, let closing = tab.closing else {
            // Leaving for another page: asked over the page, if you can see it.
            guard let window = Self.windowToAsk(over: webView) else {
                completionHandler(!mustAsk)
                if mustAsk { settleAfterStaying(webView) }
                return
            }
            return askToLeave(webView, over: window, completionHandler)
        }
        // Closing: a tab that isn't in front, or whose video is off floating,
        // comes there to ask. One at a time, and after any other sheet.
        closing.isAsking()
        tab.askingToLeave = true
        let id = tab.id
        browser.asksToLeave.append(id)
        let answer = { [weak browser] (leaves: Bool) in
            browser?.asksToLeave.removeAll { $0 == id }
            completionHandler(leaves)
        }
        Task { [weak self, weak webView, weak browser, weak tab] in
            var isFront = false, tries = 0
            while let self, let webView, let browser, let tab,
                  tab.closing === closing, tab.webView === webView, tab.controller === self {
                let host = webView.window is FloatPanel ? FloatWindow.shared.origin : webView.window ?? browser.window
                if browser.asksToLeave.first == id, host?.attachedSheet == nil {
                    if let window = Self.windowToAsk(over: webView) { return self.askToLeave(webView, over: window, answer) }
                    if !isFront {
                        isFront = true
                        if browser.tabs[tab.id] === tab { browser.select(tab) }
                        if FloatWindow.shared.holds(webView) { FloatWindow.shared.end() }
                    }
                    // Nowhere to ask (its page is kept out of sight, say). A
                    // window that's minimized or hidden asks once it's back.
                    if host?.isMiniaturized != true, !NSApp.isHidden { tries += 1 }
                    if tries > 20 {
                        tab.askingToLeave = false
                        answer(true)
                        return browser.answerClose(tab, true)
                    }
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            // Called off, closed or asleep by now: nothing to ask.
            if tab?.closing == nil { tab?.askingToLeave = false }
            answer(false)
        }
    }

    private func askToLeave(_ webView: WKWebView, over window: NSWindow, _ completionHandler: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = tab?.closing == nil ? "Leave this page?" : "Close this page?"
        alert.informativeText = "Changes you made may not be saved."
        alert.addButton(withTitle: tab?.closing == nil ? "Leave" : "Close")
        alert.addButton(withTitle: "Stay").keyEquivalent = "\u{1b}"
        tab?.showingDialog = true
        tab?.askingToLeave = true
        tab?.dialog = alert.window
        alert.beginSheetModal(for: window) { [weak self, weak webView] response in
            self?.tab?.showingDialog = false
            self?.tab?.askingToLeave = false
            let leave = response == .alertFirstButtonReturn
            if !leave, let tab = self?.tab { self?.browser?.answerClose(tab, false) }
            completionHandler(leave)
            if leave, let tab = self?.tab { self?.browser?.answerClose(tab, true) }
            if !leave, let webView { self?.settleAfterStaying(webView) }
        }
    }

    /// Staying: WebKit keeps a load Hop started (an address typed, Reload,
    /// Back) as if still under way, and the tab shows its address. Saying
    /// where the page is puts that right; not when nothing is stuck (a page's
    /// own router would hear it).
    private func settleAfterStaying(_ webView: WKWebView) {
        guard webView.isLoading else { return }
        webView.evaluateJavaScript("history.replaceState(history.state, '', location.href)", in: nil, in: .defaultClient) { _ in }
    }

    // MARK: - Signing in to a site (HTTP authentication)

    /// A site asking for a name and password before its page (HTTP Basic,
    /// Digest or NTLM): a sheet over the page, once you're looking at it.
    /// The rest (certificates, client certificates) is WebKit's own.
    func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        let methods = [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM]
        guard methods.contains(space.authenticationMethod) else { return (.performDefaultHandling, nil) }
        // Only for the page's own site: an image or frame from elsewhere
        // can't ask for a name and password in its name.
        guard challenge.previousFailureCount < 3, !space.isProxy(),
              space.host.lowercased() == (webView.url?.host()?.lowercased() ?? tab?.url?.host()?.lowercased() ?? ""),
              let window = await windowToSignIn(over: webView) else { return (.cancelAuthenticationChallenge, nil) }
        let alert = NSAlert()
        alert.messageText = "Sign in to \(space.host)"
        alert.informativeText = challenge.previousFailureCount > 0
            ? "That name and password weren’t accepted. Try again."
            : space.receivesCredentialSecurely ? "This site asks for a name and password."
            : "This site asks for a name and password, and will get them unencrypted."
        let name = NSTextField(frame: NSRect(x: 0, y: 30, width: 260, height: 24))
        name.placeholderString = "Name"
        name.stringValue = challenge.proposedCredential?.user ?? ""
        let password = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        password.placeholderString = "Password"
        let fields = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 54))
        fields.addSubview(name)
        fields.addSubview(password)
        alert.accessoryView = fields
        alert.addButton(withTitle: "Sign In")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = name.stringValue.isEmpty ? name : password
        tab?.showingDialog = true
        tab?.dialog = alert.window
        defer { tab?.showingDialog = false }
        guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, URLCredential(user: name.stringValue, password: password.stringValue, persistence: .forSession))
    }

    /// The window to sign in over. A page behind another waits until you go
    /// to it, for as long as it's still loading. Nothing else waits: not a
    /// picture in a page that's shown already, nor a tab an agent drives.
    private func windowToSignIn(over webView: WKWebView) async -> NSWindow? {
        let load = loading
        repeat {
            if let window = Self.windowToAsk(over: webView) { return window }
            guard load != nil, let tab, let browser, tab.webView === webView,
                  browser.liveAgentServer?.shouldSuppressPinPeek(for: tab, in: browser) != true else { return nil }
            try? await Task.sleep(for: .milliseconds(250))
        } while loading === load
        return nil
    }
}

/// What a click on a link does, from its mouse button and keys: ⌘ or the
/// middle button, a tab behind the page (⇧ too: a tab in front); ⌥, open in
/// split view (as in Arc; Download Linked File stays in the right-click menu);
/// ⇧, a peek.
enum LinkClick: Equatable {
    case plain, backgroundTab, foregroundTab, split, peek

    /// `buttons` as WebKit gives them: a mask, 1 for the main button, 4
    /// for the middle one.
    init(buttons: Int, flags: NSEvent.ModifierFlags) {
        if flags.contains(.command) || buttons & 4 != 0 {
            self = flags.contains(.shift) ? .foregroundTab : .backgroundTab
        } else if flags.contains(.option) {
            self = .split
        } else if flags.contains(.shift) {
            self = .peek
        } else {
            self = .plain
        }
    }
}

/// Links that would open another app (Zoom, Mail, an editor) ask first.
enum ExternalLinks {
    /// What's never handed to another app: a file on this Mac, a script, a
    /// page's own kinds of address.
    static let refused: Set<String> = ["", "file", "javascript", "data", "blob", "about", "http", "https"]

    /// `clicked`: a click you made (not a page's script clicking for you).
    static func offer(_ url: URL, from webView: WKWebView, clicked: Bool) {
        let scheme = url.scheme?.lowercased() ?? ""
        // Only for a page you're looking at, one question at a time.
        guard !refused.contains(scheme), TabController.windowToAsk(over: webView) != nil else { return }
        if clicked, scheme == "mailto" || scheme == "tel" {
            NSWorkspace.shared.open(url)
            return
        }
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: url),
              let (browser, tab) = Browser.owner(of: webView), browser.pageQuestion == nil else { return }
        let name = FileManager.default.displayName(atPath: app.path)
        let site = (webView.shownURL ?? tab.url).map { URLInput.display($0, hostOnly: true) } ?? ""
        // On a card over the page, as its other questions are.
        Task {
            guard let (ownerBrowser, ownerTab) = Browser.owner(of: webView),
                  ownerBrowser === browser, ownerTab === tab,
                  browser.pageQuestion == nil else { return }
            if await browser.ask(.openApp(name: name, app: app), site: site, tab: tab).allowed { NSWorkspace.shared.open(url) }
        }
    }
}
