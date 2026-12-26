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
            .frame(height: CardWebView.headingHeight)
            ReaderWeb(page: page, fontSize: browser.settings.readerFontSize)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .transition(.opacity)
        .onDisappear { browser.focusPage() }
        .testLabel("reader")
    }
}

/// The web view on Reader's card and page source's.
final class CardWebView: WKWebView {
    /// The card's heading, with its buttons: what goes over the page starts below it.
    static let headingHeight: CGFloat = 38

    override func cancelOperation(_ sender: Any?) { passOnEscape(sender) }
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
        // Hop's own script still runs.
        configuration.userContentController.add(CopyOnSelectHandler(browser: browser), contentWorld: .defaultClient, name: CopyOnSelect.handlerName)
        configuration.userContentController.addUserScript(CopyOnSelect.script)
        // The article's pictures go through the blocker as its page's did.
        if browser.blocksAds(on: page.baseURL) { Blocker.shared.applyRules(to: configuration.userContentController) }
        if let tab = browser.readerTab(page.tabID), let space = browser.space(tab.spaceID) {
            configuration.websiteDataStore = browser.dataStore(for: space.profileID)
        }
        let webView = CardWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        if webView.responds(to: NSSelectorFromString("_setDrawsBackground:")) { webView.setValue(false, forKey: "drawsBackground") }
        browser.readerWebView = webView
        // The keys (arrows, space, ⌘A) go to the article, not the page under it.
        DispatchQueue.main.async { webView.window?.makeFirstResponder(webView) }
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.browser = browser
        context.coordinator.tabID = page.tabID
        context.coordinator.fontSize = fontSize
        let key = "\(page.tabID)|\(page.html.count)"
        // In place, so the place you're reading stays.
        guard context.coordinator.shown != key else { return Reader.setFontSize(fontSize, in: webView) }
        context.coordinator.shown = key
        webView.loadHTMLString(Reader.document(for: page, fontSize: fontSize), baseURL: page.baseURL)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        weak var browser: Browser?
        var tabID: UUID?
        var shown = ""
        var fontSize = 0

        /// A size chosen before the article had arrived.
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Reader.setFontSize(fontSize, in: webView)
        }

        /// A link in the article opens in its tab, as on the page. Only a web
        /// address: an article from the web can't open a file on this Mac or
        /// run a script, and a link to another app is asked about first.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard action.navigationType == .linkActivated, let url = action.request.url else { return .allow }
            let scheme = url.scheme?.lowercased() ?? ""
            await MainActor.run {
                guard let browser, let tab = tabID.flatMap(browser.readerTab) else { return }
                if scheme == "http" || scheme == "https" {
                    browser.reader = nil
                    browser.load(url, in: tab)
                } else if let page = tab.webView {
                    ExternalLinks.offer(url, from: page, clicked: true)
                }
            }
            return .cancel
        }
    }
}
