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
            if let split = browser.visibleSplit {
                SplitContent(first: split.first, second: split.second, fraction: split.fraction)
            } else {
                // Always there, even with no page to show: it keeps pages parked
                // with their inspector open while another space is empty.
                WebContent(webView: tab?.webView)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                if tab?.webView == nil {
                    EmptyTabView()
                }
                if let tab, tab.isLoading {
                    ProgressLine(progress: tab.progress, tint: browser.currentSpace.tint.color)
                }
            }
            Color.clear.allowsHitTesting(false).testLabel("content")
            if let peek = browser.peek {
                PeekCard(tab: peek)
            }
            // A Little Hop window shows these itself, for its own page.
            if let page = browser.reader, browser.activeLittleID == nil, browser.littleTabs[page.tabID] == nil {
                ReaderCard(page: page)
            }
            if let page = browser.source, browser.activeLittleID == nil, browser.littleTabs[page.tabID] == nil {
                SourceCard(page: page)
            }
            if let offer = browser.passwordOffer, browser.activeLittleID == nil {
                PasswordBar(offer: offer)
            }
            if browser.findVisible, browser.activeLittleID == nil, browser.pageTab?.webView != nil {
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
    let webView: WKWebView?

    func makeNSView(context: Context) -> WebHost { WebHost() }

    func updateNSView(_ host: WebHost, context: Context) { host.show(webView) }
}

final class WebHost: NSView {
    /// Every host, for handing a page over (see viewDidMoveToWindow).
    private static let hosts = NSHashTable<WebHost>.weakObjects()
    /// The page this host was last asked to show.
    private weak var wanted: WKWebView?

    override init(frame: NSRect) {
        super.init(frame: frame)
        Self.hosts.add(self)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        NotificationCenter.default.addObserver(self, selector: #selector(pageClosed(_:)),
                                               name: WebHost.pageClosed, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("WebHost is made in code") }

    /// Posted with a page's web view as it's let go (tab closed or asleep).
    static let pageClosed = Notification.Name("HopPageClosed")

    @objc private func pageClosed(_ notification: Notification) {
        guard let page = notification.object as? WKWebView,
              let entry = parked.removeValue(forKey: ObjectIdentifier(page)) else { return }
        entry.inspector.forEach { $0.removeFromSuperview() }
    }

    private static func isInspector(_ view: NSView) -> Bool {
        String(describing: type(of: view)).hasPrefix("WKInspector")
    }

    /// Pages with their Web Inspector open, kept here hidden with it while
    /// another tab shows. An inspector taken out of the window doesn't come
    /// back, so its page stays and is only put out of sight.
    private var parked: [ObjectIdentifier: (page: WKWebView, inspector: [NSView])] = [:]

    /// SwiftUI can update a host once more on its way out, after the host
    /// replacing it took its page (a split ending, a peek kept): the page
    /// moves back, and leaves with it, blank. A page another host wants
    /// goes there as this one leaves.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window == nil else { return }
        for case let page as WKWebView in subviews where !Self.isInspector(page) {
            let others = Self.hosts.allObjects.filter { $0 !== self && $0.wanted === page }
            if let other = others.first(where: { $0.window != nil }) ?? others.first { other.show(page) }
        }
    }

    /// Shows a page, or none.
    func show(_ webView: WKWebView?) {
        wanted = webView
        let current = subviews.first { $0 is WKWebView && !$0.isHidden && !Self.isInspector($0) } as? WKWebView
        guard current !== webView || (webView != nil && webView?.superview !== self) else { return }
        // A page that went away (slept, closed) takes its inspector with it.
        for (key, entry) in parked where entry.page.superview !== self {
            entry.inspector.forEach { $0.removeFromSuperview() }
            parked[key] = nil
        }
        let showing = subviews.filter { !$0.isHidden && $0 !== webView }
        if let current, let inspector = Browser.inspector(of: current), Browser.isVisible(inspector) {
            let docked = showing.filter { $0 !== current }
            parked[ObjectIdentifier(current)] = (current, docked)
            current.isHidden = true
            docked.forEach { $0.isHidden = true }
        } else {
            showing.forEach { $0.removeFromSuperview() }
        }
        guard let webView else { return }
        if let entry = parked.removeValue(forKey: ObjectIdentifier(webView)), webView.superview === self {
            webView.isHidden = false
            entry.inspector.forEach { $0.isHidden = false }
        } else {
            webView.isHidden = false
            webView.frame = bounds
            webView.autoresizingMask = [.width, .height]
            addSubview(webView)
        }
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
            Text("Hop")
                .font(.system(size: 44, weight: .semibold, design: .rounded))
                .foregroundStyle(.quaternary)
            Button { browser.showCommandBar(.newTab) } label: {
                Label("Open something", systemImage: "magnifyingglass")
                    .padding(.horizontal, 6)
            }
            .buttonStyle(.glass)
            .testLabel("open-something")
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

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            FocusField(name: "find", text: browser.findQuery, placeholder: "Find on page", fontSize: 13,
                       onChange: { typed, _ in
                           browser.findQuery = typed
                           browser.find(backwards: false)
                       },
                       onCommand: { selector in
                           switch selector {
                           case #selector(NSResponder.insertNewline(_:)):
                               browser.find(backwards: NSEvent.modifierFlags.contains(.shift))
                           case #selector(NSResponder.cancelOperation(_:)):
                               browser.findVisible = false
                           default:
                               return false
                           }
                           return true
                       })
                .frame(width: 180)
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
    }
}
