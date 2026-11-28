import AppKit
import SwiftUI
import WebKit

/// The pages beside the sidebar: the selected tab on a rounded card, or its
/// split's panes on cards of their own with the space's backdrop showing in
/// the gaps between them.
struct ContentPane: View {
    @Environment(Browser.self) private var browser
    @Environment(TabDragSession.self) private var session

    var body: some View {
        let tab = browser.selectedTab
        let split = browser.visibleSplit
        let shown: [BrowserTab] = split?.tabs ?? tab.map { [$0] } ?? []
        ZStack(alignment: .top) {
            if shown.isEmpty {
                // No page: the card on its own, for the empty state.
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor))
                    .shadow(color: .black.opacity(0.16), radius: 5, y: 1)
            }
            // Always there, even with no page to show: it keeps pages with
            // their inspector open mounted while another space is empty.
            PaneStage(shown: shown, split: split, overlays: overlays(shown: shown))
            if split == nil, tab?.webView == nil {
                EmptyTabView()
            }
            Color.clear.allowsHitTesting(false).testLabel("content")
            DropPreviewOverlay(preview: session.preview)
            if let peek = browser.peek {
                PeekCard(tab: peek)
                // Over a peek, these belong to it.
                if let page = browser.reader, page.tabID == peek.id, browser.activeLittleID == nil {
                    ReaderCard(page: page)
                }
                if let page = browser.source, page.tabID == peek.id, browser.activeLittleID == nil {
                    SourceCard(page: page)
                }
                if let offer = browser.passwordOffer, browser.activeLittleID == nil {
                    PasswordBar(offer: offer)
                }
                if browser.findVisible, browser.activeLittleID == nil, browser.pageTab?.webView != nil {
                    FindBar()
                        .padding(.top, peek.pdfViewer != nil ? PDFViewerModel.barHeight + 10 : 10)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
    }

    /// Which pane each card goes over. A Little Hop window shows these
    /// itself, for its own page; a peek's go over the peek.
    private func overlays(shown: [BrowserTab]) -> PaneOverlays {
        guard browser.activeLittleID == nil, browser.peek == nil else { return PaneOverlays() }
        let ids = Set(shown.map(\.id))
        let focused = browser.selectedTab.flatMap { ids.contains($0.id) ? $0.id : nil }
        var overlays = PaneOverlays()
        if let page = browser.reader, ids.contains(page.tabID), browser.littleTabs[page.tabID] == nil {
            overlays.reader = page.tabID
        }
        if let page = browser.source, ids.contains(page.tabID), browser.littleTabs[page.tabID] == nil {
            overlays.source = page.tabID
        }
        if browser.passwordOffer != nil {
            // Over the page whose form asked, else the focused one.
            let target = browser.fillTarget?.webView
            overlays.password = shown.first { target != nil && $0.webView === target }?.id ?? focused
        }
        if browser.findVisible, browser.selectedTab?.webView != nil {
            overlays.find = focused
        }
        return overlays
    }
}

/// Holds one tab's web view. Each tab on screen keeps its own host as it
/// moves between being alone and being in a split, so its page is never
/// taken out of the window just because the layout changed.
struct WebContent: NSViewRepresentable {
    let webView: WKWebView?
    /// The pane you're in: its page takes the keys when it arrives.
    var isFocused = true
    /// Out of sight, still mounted (its inspector is open).
    var visible = true

    func makeNSView(context: Context) -> WebHost { WebHost() }

    func updateNSView(_ host: WebHost, context: Context) {
        if host.isHidden == visible { host.isHidden = !visible }
        host.show(webView, isFocused: isFocused && visible)
    }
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
            Self.handOver(page, from: self)
        }
    }

    /// Gives a page to the host that wants it, if one does: a window's
    /// host before one out of a window.
    static func handOver(_ page: WKWebView, from leaving: NSView? = nil) {
        let others = hosts.allObjects.filter { $0 !== leaving && $0.wanted === page }
        if let other = others.first(where: { $0.window != nil }) ?? others.first { other.show(page, isFocused: other.focused) }
    }

    /// Whether this host's pane is the one you're in.
    private var focused = false

    /// Shows a page, or none. Only the focused pane's page takes the keys:
    /// as it arrives, or as its pane becomes the focused one.
    func show(_ webView: WKWebView?, isFocused: Bool = true) {
        let gainedFocus = isFocused && !focused
        focused = isFocused
        wanted = webView
        let current = subviews.first { $0 is WKWebView && !$0.isHidden && !Self.isInspector($0) } as? WKWebView
        guard current !== webView || (webView != nil && webView?.superview !== self) else {
            if gainedFocus { focus(webView) }
            return
        }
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
        if isFocused { focus(webView) }
    }

    /// Hands the keys to the page, unless you're typing somewhere (the
    /// command bar, Find) or it has them already.
    private func focus(_ webView: WKWebView?) {
        DispatchQueue.main.async { [weak self, weak webView] in
            guard let self, self.focused, let webView, webView.superview === self, let window = webView.window,
                  !(window.firstResponder is NSTextView) else { return }
            if let responder = window.firstResponder as? NSView, responder === webView || responder.isDescendant(of: webView) {
                return
            }
            window.makeFirstResponder(webView.keyTarget)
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
            Text(Shortcuts.shared.glyphs(for: .newTab)).font(.caption).foregroundStyle(.tertiary)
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
            RowButton(symbol: "chevron.up", help: Shortcuts.shared.help("Previous", .findPrevious)) { browser.find(backwards: true) }
            RowButton(symbol: "chevron.down", help: Shortcuts.shared.help("Next", .findNext)) { browser.find(backwards: false) }
            RowButton(symbol: "xmark", help: "Close") { browser.findVisible = false }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .glassEffect(.regular, in: .capsule)
    }
}
