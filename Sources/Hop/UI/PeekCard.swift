import SwiftUI
import WebKit

/// A peeked link's page, on a card over the page underneath.
struct PeekCard: View {
    @Environment(Browser.self) private var browser
    let tab: BrowserTab
    /// Where the card sits in the page area, and its header's height, for
    /// what goes over its page (see PageNotices).
    static let inset = (top: CGFloat(26), horizontal: CGFloat(44))
    static let headerHeight: CGFloat = 40

    var body: some View {
        ZStack {
            Color.black.opacity(0.18)
                .contentShape(Rectangle())
                .onTapGesture { browser.askToClose(tab) }
                .testLabel("peek-outside")
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Favicon(tab: tab)
                    Text(tab.displayTitle)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                    if let url = tab.url {
                        Text(URLInput.display(url, hostOnly: true))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if browser.selectedTab != nil {
                        Button { browser.keepPeekInSplit() } label: {
                            Label("Split", systemImage: "rectangle.split.2x1")
                                .font(.system(size: 12))
                        }
                        .buttonStyle(.glass)
                        .testLabel("peek-split")
                    }
                    Button { browser.keepPeek() } label: {
                        Label("Open in Tab", systemImage: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.glass)
                    .testLabel("peek-keep")
                    RowButton(symbol: "xmark", help: Shortcuts.shared.help("Close", .closeTab)) { browser.askToClose(tab) }
                        .testLabel("peek-close")
                }
                .padding(.horizontal, 12)
                .frame(height: Self.headerHeight)
                ZStack(alignment: .top) {
                    Color(nsColor: .textBackgroundColor)
                    if tab.videoFloating { FloatPlaceholder(tab: tab) } else if let webView = tab.webView { PeekWeb(webView: webView) }
                    ProgressLine(tab: tab, tint: browser.currentSpace.tint.color)
                    ViewerChrome(tab: tab)
                    LinkStatus(tab: tab)
                }
            }
            .background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: .black.opacity(0.3), radius: 24, y: 8)
            .padding(.horizontal, Self.inset.horizontal)
            .padding(.vertical, Self.inset.top)
        }
        .transition(Motion.reduced ? .opacity : .scale(scale: 0.97).combined(with: .opacity))
    }
}

/// Holds the peek's web view. Keeping the peek moves the view to the main
/// page area, so this lets go of it only if it's still here.
struct PeekWeb: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> NSView { PeekWebContainer() }

    func updateNSView(_ container: NSView, context: Context) {
        // A page whose video floats is in the floating window; a page in HTML5
        // fullscreen is lent to WebKit's fullscreen window with a placeholder
        // here. Never rip it out or remove WebKit's placeholder.
        if webView.fullscreenState != .notInFullscreen {
            for view in container.subviews where PageView.isFullscreenPlaceholder(view) && view.frame != container.bounds {
                view.frame = container.bounds
            }
            return
        }
        guard webView.superview !== container, !FloatWindow.shared.holds(webView) else { return }
        container.subviews.forEach { $0.removeFromSuperview() }
        webView.frame = container.bounds
        webView.autoresizingMask = [.width, .height]
        container.addSubview(webView)
        webView.needsLayout = true
        webView.needsDisplay = true
        webView.layer?.setNeedsDisplay()
        DispatchQueue.main.async { [weak webView] in
            guard let webView, webView.fullscreenState == .notInFullscreen,
                  let window = webView.window, !(window.firstResponder is NSTextView) else { return }
            window.makeFirstResponder(webView.keyTarget)
        }
    }

    /// SwiftUI can update this once more on its way out, after the main
    /// window took the page (a Little Hop window's page kept): it comes back
    /// here, and would leave with it, leaving the main window blank. So it
    /// goes back to the host that wants it.
    static func dismantleNSView(_ container: NSView, coordinator: ()) {
        for view in container.subviews {
            if let page = view as? WKWebView, page.fullscreenState != .notInFullscreen { continue }
            view.removeFromSuperview()
            if let page = view as? WKWebView { WebHost.handOver(page) }
        }
    }

    private final class PeekWebContainer: NSView {
        override func layout() {
            super.layout()
            for view in subviews where PageView.isFullscreenPlaceholder(view) && view.frame != bounds {
                view.frame = bounds
            }
        }

        override func keyDown(with event: NSEvent) {
            // Stop unused keys from beeping when a page is hosted in Peek / Little Hop.
        }

        override func cancelOperation(_ sender: Any?) { passOnEscape(sender) }
    }
}
