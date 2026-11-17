import AppKit
import WebKit

/// A tab's link to its web view: it mirrors the page's state onto the tab and
/// answers WebKit's questions (new windows, downloads, dialogs, file pickers).
final class TabController: NSObject, WKNavigationDelegate, WKUIDelegate {
    private weak var tab: BrowserTab?
    private weak var browser: Browser?
    private weak var webView: WKWebView?
    private var observations: [NSKeyValueObservation] = []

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
        ]
    }

    func detach() {
        observations.forEach { $0.invalidate() }
        observations = []
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
    }

    private func titleChanged(_ title: String) {
        guard let tab, tab.title != title else { return }
        tab.title = title
        browser?.titleChanged(tab)
    }

    private func urlChanged(_ url: URL?) {
        guard let tab, let url, tab.url != url else { return }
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

        // ⌘-click or middle-click: a background tab.
        if clicked, action.modifierFlags.contains(.command) || action.buttonNumber == 2,
           scheme == "http" || scheme == "https", let tab, let browser {
            browser.openInBackground(url, from: tab)
            return .cancel
        }
        if ["http", "https", "about", "blob", "data", "file"].contains(scheme) { return .allow }

        // A link to another app. Only the page itself may ask, never a frame inside it.
        if action.targetFrame?.isMainFrame ?? true {
            ExternalLinks.offer(url, from: webView, clicked: clicked)
        }
        return .cancel
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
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

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let tab { browser?.didFinishLoading(tab, in: webView) }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }

    // MARK: - Windows and dialogs

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let tab, let browser else { return nil }
        // With javaScriptCanOpenWindowsAutomatically off (WebFactory), WebKit
        // only asks for a window after a click, so this is someone's choice.
        // It opens as a tab.
        let popup = WebFactory.prepare(WKWebView(frame: .zero, configuration: configuration))
        browser.adopt(popup, openedBy: tab, url: action.request.url,
                      background: action.modifierFlags.contains(.command))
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
