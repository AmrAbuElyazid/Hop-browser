import AppKit
import SwiftUI
import Translation

struct MainView: View {
    @Environment(Browser.self) private var browser
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var browser = browser
        ZStack(alignment: .leading) {
            HStack(spacing: 0) {
                if browser.sidebarVisible {
                    Sidebar()
                        .frame(width: browser.settings.sidebarWidth)
                        .overlay(alignment: .trailing) { SidebarResizer() }
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }
                ContentPane()
                    .padding(.vertical, 8)
                    .padding(.trailing, 8)
                    .padding(.leading, browser.sidebarVisible ? 0 : 8)
            }
            if !browser.sidebarVisible {
                SidebarPeek()
            }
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
                CommandBar(mode: mode, initialText: mode == .editCurrent ? browser.pageTab?.url?.absoluteString ?? "" : "")
                    .id(mode)
            }
        }
        .focusedSceneValue(\.browser, browser)
        .overlay {
            if let switcher = browser.switcher { TabSwitcherView(switcher: switcher) }
        }
        .background(KeyWindowWatch { key in
            // ⌃ let go in another window or app never reaches this one.
            guard key else { return browser.switcherCancel() }
            Browser.front = browser
            browser.window = NSApp.keyWindow
        })
        .background(WindowEventWatch(kinds: [.otherMouseDown, .otherMouseUp]) { event, _ in
            MouseSideButtons.handle(event, browser: browser)
        })
        .overlay(alignment: .bottomLeading) {
            DownloadAnnouncement(downloads: browser.downloads,
                                 width: browser.sidebarVisible ? browser.settings.sidebarWidth - 16 : 280)
                .padding(.leading, 8)
                // Above the sidebar's bottom bar, or in the page's corner.
                .padding(.bottom, browser.sidebarVisible ? 44 : 16)
        }
        .onAppear {
            if Browser.front == nil { Browser.front = browser }
            browser.openWindow = openWindow
            browser.reopenSavedWindows()
        }
        // Translate Page's session from macOS, which can ask to download languages.
        .translationTask(browser.translationRequest) { session in await browser.runTranslation(session) }
        .sheet(isPresented: $browser.creatingSpace) { SpaceEditor(space: nil) }
        .sheet(isPresented: $browser.importing) { ImportSheet() }
        .sheet(isPresented: $browser.showingLibrary) { LibraryView() }
        .sheet(item: editingSpace) { SpaceEditor(space: $0) }
    }

    private var editingSpace: Binding<Space?> {
        Binding(get: { browser.editingSpaceID.flatMap(browser.space) },
                set: { browser.editingSpaceID = $0?.id })
    }
}

/// The sidebar's right edge: drag it to make the sidebar wider or narrower.
struct SidebarResizer: View {
    @Environment(Browser.self) private var browser
    @State private var startWidth: Double?

    var body: some View {
        Color.clear
            .frame(width: 8)
            .contentShape(Rectangle())
            .pointerStyle(.frameResize(position: .trailing))
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    let start = startWidth ?? browser.settings.sidebarWidth
                    startWidth = start
                    browser.settings.sidebarWidth = min(AppSettings.widestSidebar,
                                                        max(AppSettings.narrowestSidebar, start + value.translation.width))
                }
                .onEnded { _ in startWidth = nil })
            .offset(x: 4)
            .testLabel("sidebar-resizer")
    }
}

/// The hidden sidebar, sliding out over the page while the pointer is at
/// the window's left edge, and away again once it leaves.
struct SidebarPeek: View {
    @Environment(Browser.self) private var browser
    @State private var hide: Task<Void, Never>?

    var body: some View {
        ZStack(alignment: .leading) {
            Color.clear
                .frame(width: 10)
                .frame(maxHeight: .infinity)
                .testLabel("peek-edge")
                .background(PointerWatch(moved: { x in
                    if x <= 10 {
                        show()
                    } else if x <= browser.settings.sidebarWidth + 6 {
                        hide?.cancel()
                        hide = nil
                    } else if browser.sidebarPeeking {
                        scheduleHide()
                    }
                }, left: {
                    if browser.sidebarPeeking { scheduleHide() }
                }))
            if browser.sidebarPeeking {
                Sidebar()
                    .frame(width: browser.settings.sidebarWidth)
                    .frame(maxHeight: .infinity)
                    .background {
                        ZStack {
                            Rectangle().fill(.regularMaterial)
                            LinearGradient(colors: [browser.currentSpace.tint.color.opacity(0.22),
                                                    browser.currentSpace.tint.color.opacity(0.08)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing)
                        }
                    }
                    .clipShape(UnevenRoundedRectangle(bottomTrailingRadius: 12, topTrailingRadius: 12, style: .continuous))
                    .shadow(color: .black.opacity(0.28), radius: 16, x: 3)
                    .transition(.move(edge: .leading))
            }
        }
        .frame(maxHeight: .infinity, alignment: .leading)
    }

    private func show() {
        hide?.cancel()
        hide = nil
        guard !browser.sidebarPeeking else { return }
        withAnimation(.snappy(duration: 0.22)) { browser.sidebarPeeking = true }
    }

    private func scheduleHide() {
        guard hide == nil else { return }
        hide = Task {
            try? await Task.sleep(for: .milliseconds(350))
            // Not while a row is being dragged or a menu is open from it.
            while !Task.isCancelled, browser.sidebarDragging || NSApp.windows.contains(where: Self.isMenu) {
                try? await Task.sleep(for: .milliseconds(200))
            }
            hide = nil
            guard !Task.isCancelled else { return }
            withAnimation(.snappy(duration: 0.22)) { browser.sidebarPeeking = false }
        }
    }

    private static func isMenu(_ window: NSWindow) -> Bool {
        window.isVisible && window.className.contains("Menu")
    }
}

/// Reports where the pointer is across the window, while it's on screen,
/// and when it leaves the window or Ark stops being the active app.
/// Hover areas only notice the pointer once it's inside them; this sees it
/// arrive at the very edge, however fast it got there.
struct PointerWatch: NSViewRepresentable {
    let moved: (CGFloat) -> Void
    let left: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.view = view
        context.coordinator.moved = moved
        context.coordinator.left = left
        context.coordinator.start()
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.moved = moved
        context.coordinator.left = left
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.stop() }

    final class Coordinator: NSObject {
        weak var view: NSView?
        var moved: (CGFloat) -> Void = { _ in }
        var left: () -> Void = {}
        private var monitor: Any?
        private var resign: NSObjectProtocol?
        private var exitArea: NSTrackingArea?
        private weak var areaOwner: NSView?

        func start() {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
                guard let self, let window = self.view?.window, event.window === window else { return event }
                self.moved(event.locationInWindow.x)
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

        @objc func mouseExited(with event: NSEvent) { left() }
        @objc func mouseEntered(with event: NSEvent) {}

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
enum MouseSideButtons {
    /// True if the event was one of them, and taken.
    static func handle(_ event: NSEvent, browser: Browser) -> Bool {
        guard event.buttonNumber == 3 || event.buttonNumber == 4 else { return false }
        // Acted on when let go, as a click is; the press goes nowhere either.
        if event.type == .otherMouseUp {
            if event.buttonNumber == 3 { browser.goBack() } else { browser.goForward() }
        }
        return true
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
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(kind)?.isHidden = !visible
            }
        }
    }
}
