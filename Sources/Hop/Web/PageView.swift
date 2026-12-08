import AppKit
import WebKit

/// Every page's view. It puts Hop's choices into WebKit's right-click menu:
/// WebKit offers "Open Link in New Window", which in Hop opens a tab, so it
/// says "New Tab", and a link also gets a real window (another main window;
/// from a private window, another private window) and a private window.
final class PageView: WKWebView {
    /// Where a link picked from the right-click menu opens.
    enum MenuOpen: Equatable {
        case backgroundTab, split, window, privateWindow
    }

    /// Its tab is in a private window, which offers no "Private Window" of its own.
    var isPrivate = false

    /// Every page's view that exists, for finding any that outlived its tab
    /// (see `PageLife`).
    nonisolated(unsafe) static let all = NSHashTable<PageView>.weakObjects()

    private var initialized = false
    /// Deferred wake/load work waiting for this view to enter a window and lay out.
    private var pendingWindowWork: [@MainActor () -> Void] = []

    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frame, configuration: configuration)
        initialized = true
        Self.all.add(self)
    }

    /// Runs `work` once this page is attached to a window with non-zero bounds
    /// (so restored `interactionState` lays out at the real pane width), with a
    /// `fallback` deadline so background/off-screen tabs still load promptly.
    func whenInWindow(fallback: TimeInterval = 0.35, _ work: @escaping @MainActor () -> Void) {
        guard !isClosed else { return }
        if window != nil, bounds.width > 0, bounds.height > 0 {
            work()
            return
        }
        var ran = false
        let once: @MainActor () -> Void = { [weak self] in
            guard !ran, self?.isClosed == false else { return }
            ran = true
            work()
        }
        pendingWindowWork.append(once)
        DispatchQueue.main.asyncAfter(deadline: .now() + fallback) {
            MainActor.assumeIsolated { once() }
        }
    }

    func clearPendingWindowWork() {
        pendingWindowWork = []
    }

    private func flushPendingWindowWork() {
        guard !pendingWindowWork.isEmpty, !isClosed, window != nil,
              bounds.width > 0, bounds.height > 0 else { return }
        let items = pendingWindowWork
        pendingWindowWork = []
        items.forEach { $0() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        flushPendingWindowWork()
    }

    override func layout() {
        super.layout()
        flushPendingWindowWork()
    }

    required init?(coder: NSCoder) { fatalError("made in code") }

    /// Its page is closed for good (see `closePage`).
    var isClosed = false

    /// It shows the card for a page that couldn't open (see PageError): the
    /// page's address, which Reload tries again.
    var failedURL: URL?
    /// That card is on its way (its load hasn't committed yet).
    var showingError = false

    /// Native PDFKit overlay view mounted directly inside this page view.
    var pdfViewer: PDFViewerContainer? {
        didSet {
            guard oldValue !== pdfViewer else { return }
            oldValue?.detach()
            if let pdfViewer {
                pdfViewer.frame = bounds
                addSubview(pdfViewer, positioned: .above, relativeTo: nil)
            }
        }
    }

    /// VisionKit's Live Text overlay added over a paused fullscreen video: its
    /// single-click recognizer swallows every click until playback resumes,
    /// leaving only the keyboard working (adapted from Search, Tab.swift).
    private weak var hiddenAnalysis: NSView?

    /// What WebKit leaves in a page's place while its video fills the screen.
    static func isFullscreenPlaceholder(_ view: NSView) -> Bool {
        String(describing: type(of: view)).contains("FullScreenPlaceholder")
    }

    static func isAnalysisOverlay(_ view: NSView) -> Bool {
        NSStringFromClass(type(of: view)).hasPrefix("VKCImageAnalysisOverlayView")
    }

    /// Hides VisionKit's analysis overlay during fullscreen playback so clicks
    /// reach the video player, and restores it when reused inline.
    func updateAnalysisOverlay(_ subview: NSView, inFullscreen: Bool) {
        guard Self.isAnalysisOverlay(subview) else { return }
        if inFullscreen {
            subview.isHidden = true
            hiddenAnalysis = subview
        } else if subview === hiddenAnalysis {
            subview.isHidden = false
            hiddenAnalysis = nil
        }
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        // Guard `initialized`: WebKit adds internal subviews during `super.init`
        // before `_impl` is assigned, so calling `fullscreenState` there crashes.
        if initialized, Self.isAnalysisOverlay(subview) {
            updateAnalysisOverlay(subview, inFullscreen: fullscreenState != .notInFullscreen)
        }
        // Keep Hop's PDF viewer above WebKit's own PDF HUD if WebKit re-inserts it.
        if let viewer = pdfViewer, subview !== viewer, subviews.last !== viewer {
            addSubview(viewer, positioned: .above, relativeTo: nil)
        }
    }

    /// It's showing a PDF, in WebKit's viewer: the pointer moving over it
    /// brings up WebKit's bar (see PDFPages.showBar).
    var showsPDF = false {
        didSet {
            guard showsPDF != oldValue else { return }
            if showsPDF { addTrackingArea(pdfPointer) } else { removeTrackingArea(pdfPointer) }
        }
    }

    /// WebKit hears the pointer through a tracking area of its own, not
    /// through this view, so the PDF's bar has one too, active when WebKit's
    /// is. A tracking area doesn't keep its owner; the view does.
    private lazy var pdfPointerOwner = PDFPointer(page: self)
    private lazy var pdfPointer = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                                 owner: pdfPointerOwner, userInfo: nil)

    private final class PDFPointer: NSResponder {
        weak var page: PageView?
        init(page: PageView) {
            self.page = page
            super.init()
        }

        required init?(coder: NSCoder) { fatalError("made in code") }

        override func mouseMoved(with event: NSEvent) {
            // Only where WebKit's PDF viewer is what's under the pointer, not Hop's viewer or a card over it.
            guard let page, page.pdfViewer == nil, let content = page.window?.contentView,
                  content.hitTest(content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow)?
                    .isDescendant(of: page) == true else { return }
            // After WebKit's own tracking area has had the move, whichever
            // AppKit asks first: away from the bar, WebKit hides it.
            DispatchQueue.main.async { [weak page] in
                if let page, page.showsPDF, page.pdfViewer == nil { PDFPages.showBar(on: page) }
            }
        }
    }

    /// The menu's last pick, until WebKit asks for the window. WebKit asks
    /// a moment later, once the page has answered, so the pick is kept
    /// briefly and only once.
    private var menuOpen: (kind: MenuOpen, at: Date)?

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        menuOpen = nil
        Self.arrange(menu, target: self, offersPrivate: !isPrivate)
        Self.addPageCommands(to: menu, target: self, translated: (navigationDelegate as? TabController)?.isTranslated ?? false)
        #if DEBUG
        Self.openMenu = menu
        #endif
    }

    #if DEBUG
    /// The right-click menu on screen, for UI scripts to pick from.
    static weak var openMenu: NSMenu?
    #endif

    /// The pick from the menu that asked for the window being opened, if any.
    func takeMenuOpen() -> MenuOpen? {
        defer { menuOpen = nil }
        guard let menuOpen, Date.now.timeIntervalSince(menuOpen.at) < 5 else { return nil }
        return menuOpen.kind
    }

    /// One of Hop's items: its pick, and WebKit's item that opens the window.
    final class Choice {
        let kind: MenuOpen
        let original: NSMenuItem
        init(kind: MenuOpen, original: NSMenuItem) {
            self.kind = kind
            self.original = original
        }
    }

    @objc func openFromMenu(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? Choice, let action = choice.original.action else { return }
        menuOpen = (choice.kind, .now)
        // WebKit's own item does the opening; it reads what to open from the item it's given.
        NSApp.sendAction(action, to: choice.original.target, from: choice.original)
    }

    /// WebKit's "… in New Window" items, which open tabs here.
    static let newWindowItems: [(identifier: String, title: String)] = [
        ("WKMenuItemIdentifierOpenLinkInNewWindow", "Open Link in New Tab"),
        ("WKMenuItemIdentifierOpenImageInNewWindow", "Open Image in New Tab"),
        ("WKMenuItemIdentifierOpenMediaInNewWindow", "Open Video in New Tab"),
        ("WKMenuItemIdentifierOpenFrameInNewWindow", "Open Frame in New Tab"),
    ]

    /// The page's own commands, offered after Reload when the menu is for the
    /// page itself (not a link, picture or selection), as in Arc.
    enum PageCommand: String, CaseIterable {
        case savePage, print, cast, translate, viewSource

        func title(translated: Bool) -> String {
            switch self {
            case .savePage: "Save Page As…"
            case .print: "Print…"
            case .cast: "Cast…"
            case .translate: translated ? "Show Original" : "Translate to \(PageTranslation.name(of: PageTranslation.target))"
            case .viewSource: "View Page Source"
            }
        }
    }

    static func addPageCommands(to menu: NSMenu, target: PageView?, translated: Bool = false) {
        guard let reload = menu.items.first(where: { $0.identifier?.rawValue == "WKMenuItemIdentifierReload" }) else { return }
        var index = menu.index(of: reload) + 1
        menu.insertItem(.separator(), at: index)
        index += 1
        for command in PageCommand.allCases {
            let item = NSMenuItem(title: command.title(translated: translated), action: #selector(pageCommand(_:)), keyEquivalent: "")
            item.target = target
            item.representedObject = command.rawValue
            menu.insertItem(item, at: index)
            index += 1
        }
        if index < menu.numberOfItems, !menu.items[index].isSeparatorItem { menu.insertItem(.separator(), at: index) }
    }

    @objc func pageCommand(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let command = PageCommand(rawValue: raw) else { return }
        (navigationDelegate as? TabController)?.perform(command)
    }

    /// Swaps WebKit's items for Hop's, in their place. "New Tab" opens it
    /// behind the page, as ⌘-click does.
    static func arrange(_ menu: NSMenu, target: PageView?, offersPrivate: Bool) {
        for (identifier, title) in newWindowItems {
            guard let original = menu.items.first(where: { $0.identifier?.rawValue == identifier }) else { continue }
            var index = menu.index(of: original)
            menu.removeItem(original)
            var picks: [(String, MenuOpen)] = [(title, .backgroundTab)]
            if identifier == "WKMenuItemIdentifierOpenLinkInNewWindow" {
                picks.append(("Open Link in Split View", .split))
                picks.append(("Open Link in New Window", .window))
                if offersPrivate { picks.append(("Open Link in Private Window", .privateWindow)) }
            }
            for (title, kind) in picks {
                let item = NSMenuItem(title: title, action: #selector(openFromMenu(_:)), keyEquivalent: "")
                item.target = target
                item.representedObject = Choice(kind: kind, original: original)
                menu.insertItem(item, at: index)
                index += 1
            }
        }
    }
}
