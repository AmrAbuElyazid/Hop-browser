import SwiftUI
import WebKit

/// The page's HTML, on a card over its page.
struct SourceCard: View {
    @Environment(Browser.self) private var browser
    let page: SourcePage
    @State private var wraps = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "chevron.left.forwardslash.chevron.right").foregroundStyle(.secondary)
                Text(Self.address(page.url))
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                RowButton(symbol: wraps ? "arrow.turn.down.left" : "text.word.spacing",
                          help: wraps ? "Don’t Wrap Lines" : "Wrap Lines") { wraps.toggle() }
                RowButton(symbol: "doc.on.doc", help: "Copy Source") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(page.text, forType: .string)
                }
                RowButton(symbol: "xmark", help: Shortcuts.shared.help("Back to the Page", .viewSource)) { browser.toggleSource() }
                    .testLabel("source-close")
            }
            .padding(.horizontal, 12)
            .frame(height: CardWebView.headingHeight)
            SourceWeb(page: page, wraps: wraps)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .transition(.opacity)
        .onDisappear { browser.focusPage() }
        .testLabel("source")
    }

    static func address(_ url: URL?) -> String {
        guard let url else { return "Source" }
        if url.isFileURL { return url.lastPathComponent }
        return (url.host() ?? "") + (url.path().count > 1 ? url.path() : "")
    }
}

/// The source's own view: a page Hop makes, JavaScript off, nothing loaded
/// from anywhere.
struct SourceWeb: NSViewRepresentable {
    @Environment(Browser.self) private var browser
    let page: SourcePage
    let wraps: Bool

    final class Coordinator {
        var shown = ""
        var wraps = true
        /// Working out how the source looks, until its view has it.
        var preparing: Task<Void, Never>?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = .nonPersistent()
        let webView = CardWebView(frame: .zero, configuration: configuration)
        if webView.responds(to: NSSelectorFromString("_setDrawsBackground:")) { webView.setValue(false, forKey: "drawsBackground") }
        browser.sourceWebView = webView
        // The keys (arrows, space, ⌘A) go to the source, not the page under it.
        DispatchQueue.main.async { webView.window?.makeFirstResponder(webView) }
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let coordinator = context.coordinator
        let key = "\(page.tabID)|\(page.text.utf8.count)|\(page.text.hashValue)"
        if coordinator.shown != key || (coordinator.preparing != nil && coordinator.wraps != wraps) {
            coordinator.shown = key
            coordinator.wraps = wraps
            coordinator.preparing?.cancel()
            let page = page, wraps = wraps
            coordinator.preparing = Task { [weak webView, weak coordinator] in
                let html = await Task.detached(priority: .userInitiated) { PageSource.document(for: page, wraps: wraps) }.value
                guard !Task.isCancelled, let webView else { return }
                webView.loadHTMLString(html, baseURL: nil)
                coordinator?.preparing = nil
            }
        } else if coordinator.wraps != wraps {
            // In place, so the place you're reading and your selection stay.
            // The page runs no scripts of its own; this one is Hop's.
            coordinator.wraps = wraps
            webView.callAsyncJavaScript("document.body.classList.toggle('wrap', wraps)", arguments: ["wraps": wraps],
                                        in: nil, in: .defaultClient)
        }
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.preparing?.cancel()
    }
}
