import SwiftUI
import WebKit

/// The article, on a card over its page.
struct ReaderCard: View {
    @Environment(Browser.self) private var browser
    let page: ReaderPage

    var body: some View {
        @Bindable var browser = browser
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "doc.plaintext").foregroundStyle(.secondary)
                Text(page.site.isEmpty ? "Reader" : page.site)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                Spacer()
                RowButton(symbol: "textformat.size.smaller", help: "Smaller Text") {
                    browser.settings.readerFontSize = max(13, browser.settings.readerFontSize - 1)
                }
                RowButton(symbol: "textformat.size.larger", help: "Larger Text") {
                    browser.settings.readerFontSize = min(30, browser.settings.readerFontSize + 1)
                }
                RowButton(symbol: "xmark", help: Shortcuts.shared.help("Back to the Page", .reader)) { browser.toggleReader() }
                    .testLabel("reader-close")
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            ReaderWeb(page: page, fontSize: browser.settings.readerFontSize)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .transition(.opacity)
        .onDisappear { browser.focusPage() }
        .testLabel("reader")
    }
}

/// The reader's own view, JavaScript off. A link clicked in it opens in the
/// tab, and the reader goes.
struct ReaderWeb: NSViewRepresentable {
    @Environment(Browser.self) private var browser
    let page: ReaderPage
    let fontSize: Int

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        // The article's pictures go through the blocker as its page's did.
        if browser.blocksAds(on: page.baseURL) { Blocker.shared.applyRules(to: configuration.userContentController) }
        if let tab = browser.readerTab(page.tabID), let space = browser.space(tab.spaceID) {
            configuration.websiteDataStore = browser.dataStore(for: space.profileID)
        }
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        browser.readerWebView = webView
        // The keys (arrows, space, ⌘A) go to the article, not the page under it.
        DispatchQueue.main.async { webView.window?.makeFirstResponder(webView) }
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.browser = browser
        context.coordinator.tabID = page.tabID
        let key = "\(page.tabID)|\(page.html.count)|\(fontSize)"
        guard context.coordinator.shown != key else { return }
        context.coordinator.shown = key
        webView.loadHTMLString(Reader.document(for: page, fontSize: fontSize), baseURL: page.baseURL)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        weak var browser: Browser?
        var tabID: UUID?
        var shown = ""

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard action.navigationType == .linkActivated, let url = action.request.url else { return .allow }
            await MainActor.run {
                guard let browser, let tab = tabID.flatMap(browser.readerTab) else { return }
                browser.reader = nil
                browser.load(url, in: tab)
            }
            return .cancel
        }
    }
}
