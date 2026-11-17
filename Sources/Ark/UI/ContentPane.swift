import AppKit
import SwiftUI
import WebKit

/// The page, on a rounded card beside the sidebar.
struct ContentPane: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        let tab = browser.selectedTab
        ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor))
                .shadow(color: .black.opacity(0.16), radius: 5, y: 1)
            if let webView = tab?.webView {
                WebContent(webView: webView)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                EmptyTabView()
            }
            if let tab, tab.isLoading {
                ProgressLine(progress: tab.progress, tint: browser.currentSpace.tint.color)
            }
            if browser.findVisible, tab?.webView != nil {
                FindBar()
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }
}

/// Holds the selected tab's web view. Switching tabs swaps the view in place,
/// so a tab's page is never rebuilt just because you looked away.
struct WebContent: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> WebHost { WebHost() }

    func updateNSView(_ host: WebHost, context: Context) { host.show(webView) }
}

final class WebHost: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) { fatalError("WebHost is made in code") }

    func show(_ webView: WKWebView) {
        guard webView.superview !== self else { return }
        subviews.forEach { $0.removeFromSuperview() }
        webView.frame = bounds
        webView.autoresizingMask = [.width, .height]
        addSubview(webView)
        DispatchQueue.main.async { [weak webView] in
            guard let webView, let window = webView.window, !(window.firstResponder is NSTextView) else { return }
            window.makeFirstResponder(webView)
        }
    }
}

struct EmptyTabView: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        VStack(spacing: 14) {
            Text("Ark")
                .font(.system(size: 44, weight: .semibold, design: .rounded))
                .foregroundStyle(.quaternary)
            Button { browser.showCommandBar(.newTab) } label: {
                Label("Open something", systemImage: "magnifyingglass")
                    .padding(.horizontal, 6)
            }
            .buttonStyle(.glass)
            Text("⌘T").font(.caption).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ProgressLine: View {
    let progress: Double
    let tint: Color

    var body: some View {
        GeometryReader { geometry in
            Capsule()
                .fill(tint)
                .frame(width: max(12, geometry.size.width * progress), height: 2.5)
                .animation(.easeOut(duration: 0.2), value: progress)
        }
        .frame(height: 2.5)
        .padding(.horizontal, 8)
        .padding(.top, 1)
        .allowsHitTesting(false)
    }
}

struct FindBar: View {
    @Environment(Browser.self) private var browser
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var browser = browser
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find on page", text: $browser.findQuery)
                .textFieldStyle(.plain)
                .frame(width: 180)
                .focused($focused)
                .onSubmit { browser.find(backwards: NSEvent.modifierFlags.contains(.shift)) }
                .onChange(of: browser.findQuery) { browser.find(backwards: false) }
            if browser.findMissed, !browser.findQuery.isEmpty {
                Text("Not found").font(.caption).foregroundStyle(.secondary)
            }
            RowButton(symbol: "chevron.up", help: "Previous (⇧⌘G)") { browser.find(backwards: true) }
            RowButton(symbol: "chevron.down", help: "Next (⌘G)") { browser.find(backwards: false) }
            RowButton(symbol: "xmark", help: "Close") { browser.findVisible = false }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .glassEffect(.regular, in: .capsule)
        .onAppear { focused = true }
        .onExitCommand { browser.findVisible = false }
    }
}
