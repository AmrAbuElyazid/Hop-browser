import AppKit
import SwiftUI
import Translation
import WebKit

struct MainView: View {
    @Environment(Browser.self) private var browser
    @Environment(\.openWindow) private var openWindow
    /// This window's drags of tabs, favorites and panes (see TabDragSession).
    @State private var dragSession = TabDragSession()
    /// Live sidebar width during an edge drag, committed once to settings on end.
    @State private var liveSidebarWidth: Double?

    var body: some View {
        @Bindable var browser = browser
        let sidebarWidth = liveSidebarWidth ?? browser.settings.sidebarWidth
        ZStack(alignment: .leading) {
            ContentPane()
                .padding(.vertical, 8)
                .padding(.trailing, 8)
                .padding(.leading, browser.sidebarVisible ? sidebarWidth : 8)
            if !browser.sidebarVisible {
                SidebarPeek()
            }
            PlacedSidebar(liveWidth: $liveSidebarWidth)
        }
        .background {
            ZStack {
                SpaceBackdrop(tint: browser.currentSpace.tint)
                // The margins around the page act as a title bar, sidebar or not.
                TitleBarArea()
            }
        }
        // With the sidebar away, the window's buttons would sit on the page.
        .background(WindowButtons(visible: browser.sidebarVisible || browser.sidebarPeeking))
        .ignoresSafeArea()
        .overlay {
            // A Little Hop window in front shows its own.
            if let mode = browser.commandBar, browser.activeLittleID == nil {
                CommandBar(mode: mode, initialText: mode == .editCurrent ? browser.pageTab?.url?.absoluteString ?? "" : "",
                           // The page's margins, as ContentPane lays it out.
                           page: (browser.sidebarVisible ? sidebarWidth : 8, 8))
                    .id(mode)
            }
        }
        .focusedSceneValue(\.browser, browser)
        .overlay {
            if let switcher = browser.switcher { TabSwitcherView(switcher: switcher) }
        }
        .background(KeyWindowWatch(window: { window in
            browser.window = window
            dragSession.window = window
        }) { key in
            // ⌃ let go in another window or app never reaches this one.
            guard key else { return browser.switcherCancel() }
            Browser.front = browser
        })
        .background(WindowEventWatch(kinds: [.otherMouseDown, .otherMouseUp]) { event, window in
            MouseSideButtons.handle(event, in: window, browser: browser, session: dragSession)
        })
        // Escape calls off a drag, putting back what it carried. (The drag
        // looks for it too: macOS mostly keeps the key from getting here.)
        .background(WindowEventWatch(kinds: [.keyDown]) { event, _ in
            guard dragSession.isActive, event.keyCode == 53 else { return false }
            dragSession.cancel()
            return true
        })
        // The dragged row, tile or chip, above the sidebar and the pages.
        .overlay { DragGhostLayer() }
        .overlay(alignment: .bottomLeading) {
            DownloadAnnouncement(downloads: browser.downloads,
                                 width: browser.sidebarVisible ? sidebarWidth - 16 : 280)
                .padding(.leading, 8)
                // Above the sidebar's bottom bar, or in the page's corner.
                .padding(.bottom, browser.sidebarVisible ? 54 : 16)
        }
        .onAppear {
            if Browser.front == nil { Browser.front = browser }
            browser.openWindow = openWindow
            browser.reopenSavedWindows()
        }
        // Translate Page's session from macOS, which can ask to download languages.
        .translationTask(browser.translationRequest(in: nil)) { session in await browser.runTranslation(session, in: nil) }
        .sheet(isPresented: $browser.creatingSpace) { SpaceEditor(space: nil) }
        .sheet(isPresented: $browser.importing) { ImportSheet() }
        .sheet(isPresented: $browser.showingLibrary) { LibraryView() }
        .sheet(item: editingSpace) { SpaceEditor(space: $0) }
        .sheet(item: pendingAgentApproval) { approval in
            AgentConsentSheet(approval: approval) { decision in
                browser.liveAgentServer?.approvePending(decision)
            }
        }
        .environment(dragSession)
    }

    private var editingSpace: Binding<Space?> {
        Binding(get: { browser.editingSpaceID.flatMap(browser.space) },
                set: { browser.editingSpaceID = $0?.id })
    }

    private var pendingAgentApproval: Binding<PendingAgentApproval?> {
        Binding(
            get: {
                guard !browser.isPrivate,
                      let approval = browser.liveAgentServer?.pendingApproval,
                      approval.targetWindowID == browser.windowID else { return nil }
                return approval
            },
            set: { next in
                if next == nil,
                   let current = browser.liveAgentServer?.pendingApproval,
                   current.targetWindowID == browser.windowID {
                    browser.liveAgentServer?.denyPending()
                }
            }
        )
    }
}

/// The sidebar's right edge: drag it to make the sidebar wider or narrower.
/// Tracks width in local view state during the drag and commits once to
/// `browser.settings.sidebarWidth` on mouse-up to avoid per-frame settings writes.
struct SidebarResizer: View {
    @Environment(Browser.self) private var browser
    @Binding var liveWidth: Double?
    @State private var startWidth: Double?
    @GestureState private var dragging = false

    private func finishDrag() {
        if let committed = liveWidth {
            browser.settings.sidebarWidth = committed
        }
        liveWidth = nil
        startWidth = nil
        GlassPanes.unsettle(browser.window)
    }

    var body: some View {
        Color.clear
            .frame(width: 8)
            .contentShape(Rectangle())
            .pointerStyle(.frameResize(position: .trailing))
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($dragging) { _, state, _ in state = true }
                .onChanged { value in
                    let start = startWidth ?? liveWidth ?? browser.settings.sidebarWidth
                    if startWidth == nil { startWidth = start }
                    GlassPanes.unsettle(browser.window)
                    liveWidth = min(AppSettings.widestSidebar,
                                    max(AppSettings.narrowestSidebar, start + value.translation.width))
                }
                .onEnded { _ in finishDrag() })
            .onChange(of: dragging) { _, active in
                if !active, startWidth != nil || liveWidth != nil { finishDrag() }
            }
            .onDisappear {
                if startWidth != nil || liveWidth != nil { finishDrag() }
            }
            .offset(x: 4)
            .testLabel("sidebar-resizer")
    }
}

/// The one sidebar, wherever it is: kept open beside the pages, peeking
/// out over them, or away past the window's edge. Always the same sidebar,
/// moved rather than made again, so nothing in it redraws as it comes and
/// goes, and a peek kept open settles where it is: its card fades as the
/// page makes room.
struct PlacedSidebar: View {
    @Environment(Browser.self) private var browser
    @Environment(TabDragSession.self) private var session
    @Binding var liveWidth: Double?
    /// Hidden before a folder's name was to be typed: it hides again after.
    @State private var shownForName = false

    var body: some View {
        let width = liveWidth ?? browser.settings.sidebarWidth
        let kept = browser.sidebarVisible
        // A tab carried out of a peek onto the pages: it slides away, still
        // there, so the drag that started in it goes on.
        let shown = kept || (browser.sidebarPeeking && !session.peekSlidOut)
        let card = UnevenRoundedRectangle(bottomTrailingRadius: 12, topTrailingRadius: 12, style: .continuous)
        Sidebar()
            .frame(width: width)
            .frame(maxHeight: .infinity)
            .background {
                ZStack {
                    card.fill(.regularMaterial)
                    card.fill(LinearGradient(colors: [browser.currentSpace.tint.color.opacity(0.22),
                                                      browser.currentSpace.tint.color.opacity(0.08)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                    Grain().clipShape(card)
                }
                .compositingGroup()
                .shadow(color: .black.opacity(0.28), radius: 16, x: 3)
                .opacity(browser.sidebarFloating ? 1 : 0)
            }
            .overlay(alignment: .trailing) {
                if kept { SidebarResizer(liveWidth: $liveWidth) }
            }
            .offset(x: shown ? 0 : -(width + 24))
            // Out of sight, it's out of reach: no clicks, and no frame for
            // drops to land in.
            .allowsHitTesting(shown)
            .accessibilityHidden(!shown)
            .modifier(ReportsSidebarFrame(shown: shown))
            // Hidden (⌘S) in the middle of carrying something out of it: the
            // drag is called off, as Escape would, rather than dropped
            // where it couldn't be seen.
            .onChange(of: kept || browser.sidebarPeeking) { _, inView in
                if !inView, session.source?.isFromSidebar == true { session.cancel() }
            }
            // A folder's name is typed in here, so it has to be in view.
            .onChange(of: browser.renamingFolderID) { _, id in
                if id != nil, !shown {
                    shownForName = true
                    browser.toggleSidebar()
                } else if id == nil, shownForName {
                    shownForName = false
                    browser.toggleSidebar()
                }
            }
            // Hidden while naming: from here on it's how you put it.
            .onChange(of: kept) { _, kept in
                if !kept { shownForName = false }
            }
    }
}

/// The window's left edge while the sidebar is hidden: the pointer resting
/// there slides the sidebar out over the page, and away again once it leaves.
/// Only resting: one passing by, or overshooting to the screen's edge and
/// coming straight back, leaves the page be.
struct SidebarPeek: View {
    @Environment(Browser.self) private var browser
    @Environment(TabDragSession.self) private var session
    @State private var reveal: Task<Void, Never>?
    @State private var hide: Task<Void, Never>?

    /// How long the pointer stays at the edge before the sidebar comes out:
    /// longer than it takes to notice an overshoot and come back.
    static let dwell = Duration.milliseconds(250)

    var body: some View {
        Color.clear
            .frame(width: 10)
            .frame(maxHeight: .infinity)
            .testLabel("peek-edge")
            .background(PointerWatch(moved: { x in
                if x <= 10 {
                    if browser.sidebarPeeking { keep() } else { scheduleShow() }
                    return
                }
                cancelShow()
                if x <= browser.settings.sidebarWidth + 6 {
                    keep()
                } else if browser.sidebarPeeking {
                    scheduleHide()
                }
            }, left: {
                cancelShow()
                if browser.sidebarPeeking { scheduleHide() }
            }))
            .frame(maxHeight: .infinity, alignment: .leading)
            .onChange(of: browser.sidebarPeeking) {
                if browser.sidebarPeeking, !session.isActive { session.peekSlidOut = false }
            }
            .onDisappear(perform: cancelShow)
    }

    private func scheduleShow() {
        guard reveal == nil else { return }
        reveal = Task {
            try? await Task.sleep(for: Self.dwell)
            guard !Task.isCancelled else { return }
            reveal = nil
            keep()
            browser.peekSidebar()
        }
    }

    private func cancelShow() {
        reveal?.cancel()
        reveal = nil
    }

    private func keep() {
        hide?.cancel()
        hide = nil
    }

    private func scheduleHide() {
        guard hide == nil else { return }
        hide = Task {
            try? await Task.sleep(for: .milliseconds(350))
            // Not while a row/pane is being dragged, a folder is being named or a menu is open from it.
            while !Task.isCancelled, browser.sidebarDragging || session.isActive || browser.renamingFolderID != nil
                || NSApp.windows.contains(where: Self.isMenu) {
                try? await Task.sleep(for: .milliseconds(200))
            }
            hide = nil
            guard !Task.isCancelled else { return }
            withAnimation(Motion.slide(0.22)) { browser.sidebarPeeking = false }
        }
    }

    private static func isMenu(_ window: NSWindow) -> Bool {
        window.isVisible && window.className.contains("Menu")
    }
}

/// Reports where the pointer is across the window, while it's on screen,
/// and when it leaves the window or Hop stops being the active app.
/// Hover areas only notice the pointer once it's inside them; this sees it
/// arrive at the very edge, however fast it got there.
struct PointerWatch: NSViewRepresentable {
    let moved: (CGFloat) -> Void
    let left: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = PassThroughView()
        context.coordinator.view = view
        context.coordinator.moved = moved
        context.coordinator.left = left
        context.coordinator.start()
        return view
    }

    private final class PassThroughView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.moved = moved
        context.coordinator.left = left
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.stop() }

    /// A responder, as a tracking area's owner must be: AppKit sends it
    /// `mouseExited:` by that name, sometimes without asking first (in a
    /// modal alert's loop, such as Check for Updates'). A plain object's
    /// `mouseExited(with:)` is `mouseExitedWith:` to AppKit, and Hop
    /// stopped on "unrecognized selector".
    final class Coordinator: NSResponder {
        weak var view: NSView?
        var moved: (CGFloat) -> Void = { _ in }
        var left: () -> Void = {}
        private var monitor: Any?
        private var resign: NSObjectProtocol?
        private var exitArea: NSTrackingArea?
        private weak var areaOwner: NSView?
        /// True while a left-mouse drag began inside a web page (e.g. video
        /// scrubber or text selection) so dragging near the left edge doesn't
        /// pop the sidebar over the page, while dragging panes/chrome still reveals it.
        private var dragStartedInPage = false

        func start() {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
                guard let self, let window = self.view?.window, event.window === window else { return event }
                switch event.type {
                case .leftMouseDown:
                    self.dragStartedInPage = Self.isInsideWebView(at: event.locationInWindow, in: window)
                case .leftMouseUp:
                    self.dragStartedInPage = false
                case .leftMouseDragged:
                    if !self.dragStartedInPage { self.moved(event.locationInWindow.x) }
                case .mouseMoved:
                    self.moved(event.locationInWindow.x)
                default:
                    break
                }
                return event
            }
            resign = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
                                                            object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.left() }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.view?.window, let content = window.contentView else { return }
                window.acceptsMouseMovedEvents = true
                let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                          owner: self, userInfo: nil)
                content.addTrackingArea(area)
                self.exitArea = area
                self.areaOwner = content
            }
        }

        override func mouseExited(with event: NSEvent) { left() }
        override func mouseEntered(with event: NSEvent) {}

        private static func isInsideWebView(at pointInWindow: NSPoint, in window: NSWindow) -> Bool {
            guard let content = window.contentView else { return false }
            var hit = content.hitTest(content.convert(pointInWindow, from: nil))
            while let current = hit {
                if current is WKWebView { return true }
                hit = current.superview
            }
            return false
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let resign { NotificationCenter.default.removeObserver(resign) }
            if let exitArea { areaOwner?.removeTrackingArea(exitArea) }
            monitor = nil
            resign = nil
            exitArea = nil
        }
    }
}

/// Somewhere that acts as the window's title bar: dragging moves the
/// window, and a double-click does what System Settings says a title bar's
/// double-click does (zoom to fill the screen, unless set otherwise).
struct TitleBarArea: View {
    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())
            .simultaneousGesture(TapGesture(count: 2).onEnded { Self.doubleClicked() })
    }

    static func doubleClicked() {
        guard let window = NSApp.keyWindow else { return }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window.miniaturize(nil)
        case "None": break
        default: window.zoom(nil)
        }
    }
}

/// Calls back for mouse events of some kinds in this view's window.
struct WindowEventWatch: NSViewRepresentable {
    let kinds: NSEvent.EventTypeMask
    /// Return true to keep the event from going any further.
    let handle: (NSEvent, NSWindow) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        coordinator.view = view
        coordinator.handle = handle
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: kinds) { [weak coordinator] event in
            guard let coordinator, let window = coordinator.view?.window, event.window === window else { return event }
            return coordinator.handle(event, window) ? nil : event
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { context.coordinator.handle = handle }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
        coordinator.monitor = nil
    }

    final class Coordinator {
        weak var view: NSView?
        var handle: (NSEvent, NSWindow) -> Bool = { _, _ in false }
        var monitor: Any?
    }
}

/// A mouse's side buttons go back and forward, as in other browsers.
/// WebKit leaves them to the app.
/// In a split, they act on the pane under the pointer, which becomes the
/// one you're in.
enum MouseSideButtons {
    /// True if the event was one of them, and taken. For a window of one page (Little Hop).
    static func handle(_ event: NSEvent, browser: Browser) -> Bool {
        guard event.buttonNumber == 3 || event.buttonNumber == 4 else { return false }
        if event.type == .otherMouseUp {
            if event.buttonNumber == 3 { browser.goBack() } else { browser.goForward() }
        }
        return true
    }

    /// True if the event was one of them, and taken.
    static func handle(_ event: NSEvent, in window: NSWindow, browser: Browser, session: TabDragSession) -> Bool {
        guard event.buttonNumber == 3 || event.buttonNumber == 4 else { return false }
        // Acted on when let go, as a click is; the press goes nowhere either.
        guard event.type == .otherMouseUp else { return true }
        if let tab = pane(under: event, in: window, browser: browser, session: session) {
            if browser.selectedTab !== tab { browser.focusPane(tab) }
            if event.buttonNumber == 3 { tab.webView?.goBack() } else { tab.webView?.goForward() }
        } else if event.buttonNumber == 3 {
            browser.goBack()
        } else {
            browser.goForward()
        }
        return true
    }

    /// The split pane under the pointer, when nothing covers the panes.
    private static func pane(under event: NSEvent, in window: NSWindow, browser: Browser, session: TabDragSession) -> BrowserTab? {
        guard let split = browser.visibleSplit, browser.peek == nil, browser.activeLittleID == nil,
              browser.commandBar == nil, let content = window.contentView else { return nil }
        let point = CGPoint(x: event.locationInWindow.x, y: content.bounds.height - event.locationInWindow.y)
        guard let id = session.pane(at: point) else { return nil }
        return split.tabs.first { $0.id == id }
    }
}

/// Shows or hides the window's close, minimize and zoom buttons.
struct WindowButtons: NSViewRepresentable {
    let visible: Bool

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let visible = visible
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            let keep = visible || window.styleMask.contains(.fullScreen)
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(kind)?.isHidden = !keep
            }
        }
    }
}
