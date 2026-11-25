import AppKit
import WebKit

/// A tab's link to its web view: it mirrors the page's state onto the tab and
/// answers WebKit's questions (new windows, downloads, dialogs, file pickers).
final class TabController: NSObject, WKNavigationDelegate, WKUIDelegate {
    private weak var tab: BrowserTab?
    private weak var browser: Browser?
    private weak var webView: WKWebView?
    private var observations: [NSKeyValueObservation] = []
    /// File names the main frame's responses suggest, by address: a PDF's
    /// name once it's shown. Kept, since a page brought back from history
    /// may come without asking again.
    private var responseNames: [URL: String] = [:]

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
                MainActor.assumeIsolated { self?.urlChanged(view.url) }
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
                MainActor.assumeIsolated { self?.tab?.usingCamera = view.cameraCaptureState == .active }
            },
            webView.observe(\.microphoneCaptureState, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.tab?.usingMicrophone = view.microphoneCaptureState == .active }
            },
        ]
    }

    func detach() {
        observations.forEach { $0.invalidate() }
        observations = []
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
    }

    private func titleChanged(_ title: String) {
        // A PDF has no title of its own: its file name, as in Safari.
        let title = title.isEmpty ? tab?.pdfName ?? "" : title
        guard let tab, tab.title != title else { return }
        tab.title = title
        browser?.titleChanged(tab)
    }

    private func urlChanged(_ url: URL?) {
        guard let tab, let url, tab.url != url else { return }
        tab.readerAvailable = false
        browser?.pageNavigated(tab)
        let hostChanged = tab.url?.host() != url.host()
        tab.url = url
        if hostChanged { tab.favicon = url.host().flatMap(Favicons.cached) }
        browser?.urlChanged(tab)
    }

    // MARK: - Navigation

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        if action.shouldPerformDownload { return .download }
        guard let url = action.request.url else { return .allow }
        let scheme = url.scheme?.lowercased() ?? ""
        let clicked = action.navigationType == .linkActivated

        if clicked, scheme == "http" || scheme == "https", let tab, let browser {
            let click = LinkClick(buttons: action.buttonNumber, flags: action.modifierFlags)
            switch click {
            case .backgroundTab, .foregroundTab:
                browser.openInNewTab(url, from: tab, background: click == .backgroundTab)
                return .cancel
            case .split:
                // ⌥-click opens the link in split view beside the current pane (Arc's behavior).
                // In Little Hop there's no split view, so open as a tab.
                if browser.littleTabs[tab.id] != nil {
                    browser.openInNewTab(url, from: tab, background: false)
                } else if browser.peek === tab {
                    browser.closePeek()
                    browser.openNewTabInSplit(url)
                } else {
                    browser.openNewTabInSplit(url, beside: tab)
                }
                return .cancel
            case .peek, .plain:
                // ⇧-click, or a pinned tab's link to another site: Peek.
                // Not from a frame, a peek or a Little Hop window.
                if action.targetFrame?.isMainFrame ?? true, browser.peek !== tab,
                   !browser.littleTabs.values.contains(where: { $0 === tab }),
                   click == .peek || browser.peeksFromPin(url, in: tab, on: webView.url) {
                    browser.peek(url, from: tab)
                    return .cancel
                }
            }
        }
        if ["http", "https", "about", "blob", "data", "file"].contains(scheme) {
            // The blocker on or off for where the page is going, before it
            // loads. Not for a link opening a window (no target frame): that
            // page gets its own controller, tuned when it navigates.
            if action.targetFrame?.isMainFrame == true, let browser {
                Blocker.shared.tune(webView.configuration.userContentController, on: browser.blocksAds(on: url))
            }
            return .allow
        }

        // A link to another app. Only the page itself may ask, never a frame inside it.
        if action.targetFrame?.isMainFrame ?? true {
            ExternalLinks.offer(url, from: webView, clicked: clicked)
        }
        return .cancel
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if response.isForMainFrame, let url = response.response.url.map(Self.withoutFragment) {
            if responseNames.count > 50 { responseNames = [:] }
            responseNames[url] = response.response.suggestedFilename
        }
        if !response.canShowMIMEType { return .download }
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse,
           let disposition = http.value(forHTTPHeaderField: "Content-Disposition"),
           disposition.lowercased().hasPrefix("attachment") {
            return .download
        }
        return .allow
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        browser?.downloads.track(download)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        browser?.downloads.track(download)
    }

    /// The same document wherever in it you are ("#page=3").
    private static func withoutFragment(_ url: URL) -> URL {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.fragment = nil
        return parts?.url ?? url
    }

    /// The download button on WebKit's PDF bar, which hands the file over
    /// whole, through a method outside WebKit's public interface;
    /// unanswered, the button does nothing.
    @objc(_webView:saveDataToFile:suggestedFilename:mimeType:originatingURL:)
    func saveData(_ webView: WKWebView, data: Data, suggestedFilename: String, mimeType: String?, originatingURL: URL?) {
        // A private window's leaves no address behind in macOS's record of downloads.
        browser?.downloads.save(data, named: suggestedFilename, from: browser?.isPrivate == true ? nil : originatingURL)
    }

    /// "Download Linked File" and "Download Image" from the right-click
    /// menu. WebKit hands these over only through this method, outside its
    /// public interface; unanswered, they never start.
    @objc(_webView:contextMenuDidCreateDownload:)
    func contextMenuDidCreate(_ webView: WKWebView, download: WKDownload) {
        browser?.downloads.track(download)
    }

    /// WebKit's word on picture in picture: the page's video went in or
    /// came out, however it happened (Hop, the page's own button, or the
    /// floating window's).
    @objc(_webView:hasVideoInPictureInPictureDidChange:)
    func pictureInPictureChanged(_ webView: WKWebView, hasVideo: Bool) {
        guard let tab, tab.webView === webView else { return }
        browser?.setFloating(tab, hasVideo)
    }

    /// The floating window's "back to the tab" button: WebKit puts the
    /// video back into its page once the page is on screen.
    @objc(_webViewFullscreenMayReturnToInline:)
    func fullscreenMayReturnToInline(_ webView: WKWebView) {
        guard let tab, tab.webView === webView else { return }
        browser?.revealForReturningVideo(tab)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        let suggested = webView.url.map(Self.withoutFragment).flatMap { responseNames[$0] }
        let pdf = PDFPages.isShowingPDF(webView) ? PDFPages.fileName(suggested, url: webView.url) : nil
        (webView as? PageView)?.showsPDF = pdf != nil
        let wasPDF = tab?.pdfName != nil
        tab?.pdfName = pdf
        tab?.pdfLoaded = false
        tab?.pdfLoadGeneration += 1
        (webView as? PageView)?.pdfViewer = nil
        tab?.pdfViewer = nil
        // Its title is its name, until a page after it has its own.
        if pdf != nil || wasPDF { titleChanged(webView.title ?? "") }
        // A PDF zooms itself (see Browser.zoom); a site's zoom is for its pages.
        if pdf == nil { browser?.applySiteZoom(webView, url: webView.url) }
        // Whatever the address, a new page means its article in Reader, its
        // source and its translation are gone. Restore any page brought back
        // from WebKit's back/forward cache (a no-op on fresh pages).
        guard let tab, let browser else { return }
        browser.closePageViews(of: tab)
        tab.translation = nil
        Task { await PageTranslation.restore(webView) }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let tab, tab.pdfName != nil {
            tab.pdfLoaded = true
            browser?.attachPDFViewerIfNeeded(to: tab, in: webView)
        }
        if let tab { browser?.didFinishLoading(tab, in: webView) }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        tab?.translation = nil
        webView.reload()
    }

    // MARK: - Camera and microphone

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        guard let tab, let browser else { return .deny }
        return await browser.askForCapture(type, host: origin.host, tab: tab, in: webView)
    }

    // MARK: - Location

    /// A page asking where you are. WebKit asks this through a method that
    /// isn't public on the Mac; unanswered, every page is refused. Only the
    /// page in front may ask, for itself (not a frame from another site).
    @objc(_webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:)
    func askedForLocation(_ webView: WKWebView, origin: WKSecurityOrigin, frame: WKFrameInfo,
                          decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        guard let tab, let browser, frame.securityOrigin.host == origin.host, frame.securityOrigin.protocol == origin.protocol else {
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
        // A pinned tab's link that opens a window, to another site: Peek, as a plain link would.
        if picked == nil, let url, browser.peeksFromPin(url, in: tab, on: webView.url) {
            return browser.peekPopup(configuration, from: tab, url: url)
        }
        // Its own scripts and blocker, so tuning it for its site leaves its opener's alone.
        configuration.userContentController = WebFactory.makeContentController(browser: browser)
        Blocker.shared.tune(configuration.userContentController, on: browser.blocksAds(on: url))
        let popup = WebFactory.prepare(PageView(frame: .zero, configuration: configuration))
        if picked == .split, browser.littleTabs[tab.id] == nil {
            browser.adoptInSplit(popup, openedBy: tab, url: url)
            return popup
        }
        browser.adopt(popup, openedBy: tab, url: url,
                      background: picked == .backgroundTab || action.modifierFlags.contains(.command))
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        if let tab { browser?.close(tab) }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        let alert = Self.alert(from: frame, message)
        alert.addButton(withTitle: "OK")
        await present(alert, over: webView)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        let alert = Self.alert(from: frame, message)
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        return await present(alert, over: webView) == .alertFirstButtonReturn
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
        let alert = Self.alert(from: frame, prompt)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = defaultText ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        return await present(alert, over: webView) == .alertFirstButtonReturn ? field.stringValue : nil
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        if let window = webView.window {
            return await panel.beginSheetModal(for: window) == .OK ? panel.urls : nil
        }
        return panel.runModal() == .OK ? panel.urls : nil
    }

    private static func alert(from frame: WKFrameInfo, _ text: String) -> NSAlert {
        let alert = NSAlert()
        let host = frame.securityOrigin.host
        alert.messageText = host.isEmpty ? "This page says" : "\(host) says"
        alert.informativeText = text
        return alert
    }

    @discardableResult
    private func present(_ alert: NSAlert, over webView: WKWebView) async -> NSApplication.ModalResponse {
        if let window = webView.window { return await alert.beginSheetModal(for: window) }
        return alert.runModal()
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
    static func offer(_ url: URL, from webView: WKWebView, clicked: Bool) {
        let scheme = url.scheme?.lowercased() ?? ""
        if clicked, scheme == "mailto" || scheme == "tel" {
            NSWorkspace.shared.open(url)
            return
        }
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { return }
        let name = FileManager.default.displayName(atPath: app.path)
        let alert = NSAlert()
        alert.messageText = "Open \(name)?"
        alert.informativeText = "\(webView.url.map { URLInput.display($0, hostOnly: true) } ?? "This page") wants to open \(name)."
        alert.addButton(withTitle: "Open")
        alert.addButton(withTitle: "Cancel")
        Task {
            let response: NSApplication.ModalResponse
            if let window = webView.window {
                response = await alert.beginSheetModal(for: window)
            } else {
                response = alert.runModal()
            }
            if response == .alertFirstButtonReturn { NSWorkspace.shared.open(url) }
        }
    }
}
