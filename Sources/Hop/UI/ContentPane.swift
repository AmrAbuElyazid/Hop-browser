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
            // Nothing once the drag is called off, even if the pointer still moves.
            DropPreviewOverlay(preview: session.isActive ? session.preview : nil)
            if let peek = browser.peek {
                PeekCard(tab: peek)
                // Over a peek, these belong to it.
                if let page = browser.reader, page.tabID == peek.id {
                    ReaderCard(page: page)
                }
                if let page = browser.source, page.tabID == peek.id {
                    SourceCard(page: page)
                }
                // In the peek's page, under its header.
                PageNotices(tab: peek, find: browser.showsFind(over: peek), password: browser.offersPassword(over: peek),
                            top: peek.viewerBarHeight)
                    .padding(.top, PeekCard.inset.top + PeekCard.headerHeight)
                    .padding(.bottom, PeekCard.inset.top)
                    .padding(.horizontal, PeekCard.inset.horizontal)
            }
        }
    }

    /// Which pane each card goes over: its own page's. A Little Hop window
    /// shows its page's itself; a peek's go over the peek.
    private func overlays(shown: [BrowserTab]) -> PaneOverlays {
        guard browser.peek == nil else { return PaneOverlays() }
        let ids = Set(shown.map(\.id))
        var overlays = PaneOverlays()
        if let page = browser.reader, ids.contains(page.tabID), browser.littleTabs[page.tabID] == nil {
            overlays.reader = page.tabID
        }
        if let page = browser.source, ids.contains(page.tabID), browser.littleTabs[page.tabID] == nil {
            overlays.source = page.tabID
        }
        overlays.password = shown.first(where: browser.offersPassword)?.id
        overlays.find = shown.first { $0.webView != nil && browser.showsFind(over: $0) }?.id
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
    /// Out of sight, still mounted (its inspector is open, it is on a call,
    /// its video is in fullscreen, or it awaits float).
    var visible = true
    /// Keep the host unhidden (`alphaValue = 0`) while out of sight so WebKit
    /// keeps live camera/mic loops and fullscreen placeholders intact.
    var keepAliveHidden = false

    func makeNSView(context: Context) -> WebHost { WebHost() }

    func updateNSView(_ host: WebHost, context: Context) {
        host.show(webView, isFocused: isFocused && visible, visible: visible, keepAliveHidden: keepAliveHidden)
    }
}

extension NSView {
    /// An Escape the page here had no use for goes on to the window, unless
    /// that would only take it out of full screen (see WebHost).
    func passOnEscape(_ sender: Any?) {
        if window?.styleMask.contains(.fullScreen) == true { return }
        nextResponder?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: sender)
    }
}

final class WebHost: NSView {
    /// Every host, for handing a page over (see viewDidMoveToWindow).
    private static let hosts = NSHashTable<WebHost>.weakObjects()
    /// The page this host was last asked to show.
    private weak var wanted: WKWebView?
    /// Last frame reported to `GlassPanes`, so steady-state layouts don't unsettle repeatedly.
    private var lastGlassFrame: NSRect = .zero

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
        if let window {
            GlassPanes.unsettle(window)
            return
        }
        if let old = mutedPage {
            mutedPage = nil
            let covered = Browser.owning(old)?.coveredPages.contains(old) == true
            WebFactory.ignoresPointer(old, covered)
        }
        for case let page as WKWebView in subviews
            where !Self.isInspector(page) && page.fullscreenState == .notInFullscreen {
            Self.handOver(page, from: self)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = frame.size != newSize
        super.setFrameSize(newSize)
        if changed, window != nil { GlassPanes.unsettle(window) }
    }

    override func layout() {
        super.layout()
        if frame != lastGlassFrame {
            lastGlassFrame = frame
            GlassPanes.unsettle(window)
        }
        // Keep WebKit's fullscreen placeholder sized to this host so exiting
        // fullscreen returns the page at the window's current pane size.
        for view in subviews where PageView.isFullscreenPlaceholder(view) && view.frame != bounds {
            view.frame = bounds
        }
    }

    /// Nothing reaches a host kept mounted out of sight.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard visible else { return nil }
        return super.hitTest(point)
    }

    /// Unused keys returned by WebKit stop here instead of falling off the
    /// responder chain and triggering macOS's error beep (adapted from Search,
    /// Stage.swift).
    override func keyDown(with event: NSEvent) {
        guard wanted != nil else { return super.keyDown(with: event) }
    }

    /// Unused Escape returned from a page in macOS window fullscreen (⌃⌘F)
    /// stops here instead of bubbling to AppKit and kicking the window out of
    /// fullscreen, matching Safari. HTML5 fullscreen videos live in WebKit's
    /// own fullscreen window and still exit on Escape as expected.
    override func cancelOperation(_ sender: Any?) {
        if wanted != nil { return passOnEscape(sender) }
        nextResponder?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: sender)
    }

    /// Gives a page to the host that wants it, if one does: a window's
    /// host before one out of a window.
    static func handOver(_ page: WKWebView, from leaving: NSView? = nil) {
        let others = hosts.allObjects.filter { $0 !== leaving && $0.wanted === page }
        if let other = others.first(where: { $0.window != nil }) ?? others.first {
            other.show(page, isFocused: other.focused, visible: other.visible, keepAliveHidden: other.keepAliveHidden)
        }
    }

    /// Whether this host's pane is the one you're in.
    private var focused = false
    /// Whether this host is currently shown on screen.
    private var visible = true
    private var keepAliveHidden = false
    /// The specific invisible keep-alive page whose pointer tracking this host
    /// muted (never a fullscreen or floating page).
    private weak var mutedPage: WKWebView?

    private func updatePointerMute(for webView: WKWebView?) {
        let target: WKWebView? = (!visible && keepAliveHidden)
            ? webView.flatMap { $0.fullscreenState == .notInFullscreen && !FloatWindow.shared.holds($0) ? $0 : nil }
            : nil
        guard mutedPage !== target else { return }
        if let old = mutedPage {
            mutedPage = nil
            let covered = Browser.owning(old)?.coveredPages.contains(old) == true
            WebFactory.ignoresPointer(old, covered)
        }
        if let target {
            mutedPage = target
            WebFactory.ignoresPointer(target, true)
        }
    }

    /// Shows a page, or none. Only the focused pane's page takes the keys:
    /// as it arrives, or as its pane becomes the focused one.
    func show(_ webView: WKWebView?, isFocused: Bool = true, visible: Bool = true, keepAliveHidden: Bool = false) {
        let gainedFocus = isFocused && !focused
        let becameVisible = visible && !self.visible
        let visibilityChanged = visible != self.visible
        focused = isFocused
        self.visible = visible
        self.keepAliveHidden = keepAliveHidden
        wanted = webView

        if visible {
            if isHidden { isHidden = false }
            if alphaValue != 1 { alphaValue = 1 }
        } else if keepAliveHidden {
            if isHidden { isHidden = false }
            if alphaValue != 0 { alphaValue = 0 }
            // An unseen live call/fullscreen host must never keep keyboard focus.
            if let webView, let window = webView.window, window === self.window,
               let responder = window.firstResponder as? NSView,
               responder === webView || responder.isDescendant(of: webView) {
                window.makeFirstResponder(nil)
            }
        } else {
            if !isHidden { isHidden = true }
            if alphaValue != 1 { alphaValue = 1 }
        }
        if visibilityChanged { GlassPanes.unsettle(window) }
        updatePointerMute(for: webView)

        // A page in HTML5 fullscreen has been lent to WebKit's fullscreen window,
        // leaving a WKFullScreenPlaceholderView here. Never remove the placeholder
        // or yank the WKWebView back out of fullscreen on SwiftUI updates.
        if let webView, webView.fullscreenState != .notInFullscreen {
            for view in subviews where PageView.isFullscreenPlaceholder(view) && view.frame != bounds {
                view.frame = bounds
            }
            return
        }

        let current = subviews.first { $0 is WKWebView && !$0.isHidden && !Self.isInspector($0) } as? WKWebView
        guard current !== webView || (webView != nil && webView?.superview !== self) else {
            if gainedFocus || (becameVisible && isFocused) { focus(webView) }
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
            for view in showing {
                if let page = view as? WKWebView, page.fullscreenState != .notInFullscreen { continue }
                if PageView.isFullscreenPlaceholder(view) { continue }
                view.removeFromSuperview()
            }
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
            // Coming back into a window, WebKit can hold a stale/empty frame
            // until asked to redraw.
            webView.needsLayout = true
            webView.needsDisplay = true
            webView.layer?.setNeedsDisplay()
        }
        if isFocused { focus(webView) }
    }

    /// Hands the keys to the page, unless you're typing somewhere (the
    /// command bar, Find) or it has them already. Retries once after SwiftUI
    /// finishes settling so keyboard controls don't drop on tab/PiP return.
    private func focus(_ webView: WKWebView?) {
        func attempt(host: WebHost, page: WKWebView) {
            guard host.focused, host.visible, page.superview === host,
                  page.fullscreenState == .notInFullscreen, !FloatWindow.shared.holds(page),
                  let window = page.window, !(window.firstResponder is NSTextView) else { return }
            if let responder = window.firstResponder as? NSView, responder === page || responder.isDescendant(of: page) {
                return
            }
            window.makeFirstResponder(page.keyTarget)
        }
        DispatchQueue.main.async { [weak self, weak webView] in
            guard let self, let webView else { return }
            attempt(host: self, page: webView)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self, weak webView] in
                guard let self, let webView else { return }
                attempt(host: self, page: webView)
            }
        }
    }
}

/// What a space with no tab open shows: a field to type in. It only looks
/// like one: a click, or the first key typed, opens the command bar right
/// where it is, and the key lands there.
struct EmptyTabView: View {
    @Environment(Browser.self) private var browser
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let middle = CommandBar.fieldMiddle(in: size.height)
            let width = CommandBar.width(over: size.width)
            let space = browser.currentSpace
            let dark = colorScheme == .dark
            if browser.selectedTab == nil {
                HopLandscape(tint: space.tint.color)
                    .frame(height: min(size.height * 0.50, size.width * 0.35))
                    .mask(LinearGradient(stops: [.init(color: .clear, location: 0),
                                                 .init(color: .black, location: 0.32)],
                                         startPoint: .top, endPoint: .bottom))
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .background(HopLandscape.sky(dark: dark))
                    .clipShape(.rect(cornerRadius: 10))
            }
            Button { browser.showCommandBar(.newTab) } label: {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                    Text("Search or enter address").lineLimit(1)
                    Spacer(minLength: 0)
                    KeyHint(text: Shortcuts.shared.glyphs(for: .newTab))
                }
                .font(.system(size: 17))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .frame(height: 54)
                .background(Self.shape.fill(Color(nsColor: .textBackgroundColor).opacity(0.8)))
                .overlay(Self.shape.strokeBorder(.primary.opacity(0.12)))
                .contentShape(Self.shape)
            }
            .buttonStyle(.plain)
            .pointerStyle(.horizontalText)
            .shadow(color: .black.opacity(dark ? 0.16 : 0.08), radius: 16, y: 6)
            .accessibilityLabel("Search or enter address")
            .testLabel("open-something")
            .frame(width: width)
            .position(x: size.width / 2, y: middle)
            .opacity(browser.commandBar == nil || browser.activeLittleID != nil ? 1 : 0)
        }
        .background(WindowEventWatch(kinds: [.keyDown]) { event, window in
            guard browser.commandBar == nil, browser.switcher == nil, Self.isTyping(event, in: window) else { return false }
            browser.showCommandBar(.newTab)
            // Round again: the command bar holds keys until its field is up
            // (see KeyBuffer), then hands them over in order.
            NSApp.postEvent(event, atStart: true)
            return true
        })
    }

    private static let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)

    /// A character typed with nothing else taking it: no shortcut, no
    /// arrow or Escape, and no rename, Find or page holding the keyboard.
    static func isTyping(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard window.isKeyWindow, window.attachedSheet == nil,
              event.modifierFlags.isDisjoint(with: [.command, .control, .function]),
              let scalar = event.characters?.unicodeScalars.first,
              !CharacterSet.controlCharacters.contains(scalar),
              !CharacterSet.whitespacesAndNewlines.contains(scalar),
              !(0xF700...0xF8FF).contains(scalar.value) else { return false }
        var responder = window.firstResponder as? NSView
        while let view = responder {
            if view is NSText || view is NSTextField || view is WKWebView { return false }
            responder = view.superview
        }
        return true
    }
}

struct ProgressLine: View {
    let tab: BrowserTab
    let tint: Color

    var body: some View {
        if tab.isLoading {
            GeometryReader { geometry in
                Capsule()
                    .fill(tint)
                    .frame(width: max(12, geometry.size.width * tab.progress), height: 2.5)
                    .animation(.easeOut(duration: 0.2), value: tab.progress)
            }
            .frame(height: 2.5)
            .padding(.horizontal, 8)
            .padding(.top, 1)
            .allowsHitTesting(false)
        }
    }
}

struct FindBar: View {
    @Environment(Browser.self) private var browser

    /// What the search found, in words.
    private var answer: String? {
        guard !browser.findQuery.isEmpty else { return nil }
        return browser.findMissed ? "Not found" : browser.findCount?.text
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            FocusField(name: "find", text: browser.findQuery, placeholder: "Find on page", fontSize: 13,
                       focusRequests: browser.findRequests,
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
                .frame(minWidth: 80, maxWidth: 180)
            if let answer {
                Text(answer).font(.caption).monospacedDigit().foregroundStyle(.secondary).lineLimit(1).fixedSize()
            }
            RowButton(symbol: "chevron.up", help: Shortcuts.shared.help("Previous", .findPrevious)) { browser.find(backwards: true) }
                .testLabel("find-previous")
            RowButton(symbol: "chevron.down", help: Shortcuts.shared.help("Next", .findNext)) { browser.find(backwards: false) }
                .testLabel("find-next")
            RowButton(symbol: "xmark", help: "Close") { browser.findVisible = false }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .glassEffect(.regular, in: .capsule)
        // The keyboard stays in the field, so VoiceOver is told.
        .onChange(of: answer) { if let answer { AccessibilityNotification.Announcement(answer).post() } }
    }
}
