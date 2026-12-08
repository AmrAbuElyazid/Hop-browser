import AppKit
import SwiftUI

/// A Little Hop window: one page, a slim bar, and a way into the main window.
struct LittleHopWindow: View {
    @Environment(Browser.self) private var browser
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openWindow) private var openWindow
    let id: UUID?

    var body: some View {
        if let id, let tab = browser.littleTab(id) {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Favicon(tab: tab)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(tab.displayTitle).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                        if let url = tab.url {
                            Text(URLInput.display(url, hostOnly: true)).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    Button {
                        browser.keepLittle(id)
                        openWindow(id: "main")
                        dismissWindow()
                    } label: {
                        Label("Open in Hop", systemImage: "arrow.up.left.and.arrow.down.right").font(.system(size: 12))
                    }
                    .buttonStyle(.glass)
                    .keyboardShortcut("o", modifiers: [.command])
                    .testLabel("little-keep")
                }
                .padding(.leading, 78)   // the window's buttons
                .padding(.trailing, 10)
                .frame(height: 40)
                .background(TitleBarArea())
                ZStack(alignment: .top) {
                    Color(nsColor: .textBackgroundColor)
                    if tab.videoFloating { FloatPlaceholder(tab: tab) } else if let webView = tab.webView { PeekWeb(webView: webView) }
                    ProgressLine(tab: tab, tint: browser.currentSpace.tint.color)
                    if let pdf = tab.pdfViewer { PDFChrome(tab: tab, pdf: pdf) }
                    // While this window is in front, its page's reader, source, password bar and find bar show here.
                    if browser.activeLittleID == id {
                        if let page = browser.reader, page.tabID == id { ReaderCard(page: page) }
                        if let page = browser.source, page.tabID == id { SourceCard(page: page) }
                        if let offer = browser.passwordOffer { PasswordBar(offer: offer) }
                        if browser.findVisible {
                            FindBar()
                                .padding(.top, tab.pdfViewer != nil ? PDFViewerModel.barHeight + 10 : 10)
                                .padding(.horizontal, 10)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                    }
                }
            }
            .background(SpaceBackdrop(tint: browser.currentSpace.tint))
            .ignoresSafeArea()
            .overlay {
                if let mode = browser.commandBar, browser.activeLittleID == id {
                    CommandBar(mode: mode, initialText: mode == .editCurrent ? tab.url?.absoluteString ?? "" : "").id(mode)
                }
            }
            .background(KeyWindowWatch { key in
                if key { browser.activeLittleID = id } else if browser.activeLittleID == id { browser.activeLittleID = nil }
            })
            // In front and taking keys as it opens. A link from another app
            // also brings Hop forward, and that put the main window back in
            // front of it, so ⌘W and typing went there.
            .background(TakesKeyOnOpen())
            .background(WindowEventWatch(kinds: [.otherMouseDown, .otherMouseUp]) { event, _ in
                MouseSideButtons.handle(event, browser: browser)
            })
            .overlay(alignment: .bottomLeading) {
                if browser.activeLittleID == id {
                    DownloadAnnouncement(downloads: browser.downloads, width: 280).padding(12)
                }
            }
            .onAppear { if browser.openWindow == nil { browser.openWindow = openWindow } }
            .onDisappear { browser.closeLittle(id) }
        } else {
            Color.clear.onAppear { dismissWindow() }
        }
    }
}

/// Makes its window the key one, once, as it first appears.
struct TakesKeyOnOpen: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Watcher() }
    func updateNSView(_ view: NSView, context: Context) {}

    final class Watcher: NSView {
        private var done = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard !done, let window else { return }
            done = true
            // After Hop has finished coming forward, which picks its own window.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak window] in
                window?.makeKeyAndOrderFront(nil)
            }
        }
    }
}

/// Tells whether this view's window is the one in front, and which window
/// it is as soon as it's in one: a window made key while Hop wasn't active
/// (Sparkle reopening it, say) can take the keys without any notice.
struct KeyWindowWatch: NSViewRepresentable {
    var window: (NSWindow) -> Void = { _ in }
    let changed: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = WatchView()
        context.coordinator.view = view
        context.coordinator.changed = changed
        context.coordinator.window = window
        let center = NotificationCenter.default
        let coordinator = context.coordinator
        view.arrived = { [weak coordinator] window in
            DispatchQueue.main.async {
                coordinator?.window(window)
                // A window already in front when this arrives (its content
                // came a moment after it opened) has sent its notice already.
                if window.isKeyWindow { coordinator?.changed(true) }
            }
        }
        coordinator.observers = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak coordinator] note in
                MainActor.assumeIsolated {
                    guard let coordinator, let window = note.object as? NSWindow, window === coordinator.view?.window else { return }
                    coordinator.changed(name == NSWindow.didBecomeKeyNotification)
                }
            }
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.changed = changed
        context.coordinator.window = window
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.observers.forEach(NotificationCenter.default.removeObserver)
    }

    final class Coordinator {
        weak var view: NSView?
        var changed: (Bool) -> Void = { _ in }
        var window: (NSWindow) -> Void = { _ in }
        var observers: [NSObjectProtocol] = []
    }

    final class WatchView: NSView {
        var arrived: (NSWindow) -> Void = { _ in }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                // Hop manages its own session/tab restoration; skip AppKit's
                // window-backing snapshot captures on quit/backgrounding.
                window.disableSnapshotRestoration()
                arrived(window)
            }
        }
    }
}
