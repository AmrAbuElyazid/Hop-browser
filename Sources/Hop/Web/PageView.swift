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

    /// Told of each click and key on the page, and of each address Hop
    /// opens in it (see DownloadGate).
    var onInput: (@MainActor () -> Void)?
    var onOpen: (@MainActor (WKNavigation?) -> Void)?

    override func mouseDown(with event: NSEvent) {
        onInput?()
        super.mouseDown(with: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        onInput?()
        super.otherMouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        // Not Escape, a held key or a shortcut: those aren't for the page's
        // links. ⌘Return is: it opens one in a new tab.
        let isReturn = [36, 76].contains(event.keyCode)
        if !event.isARepeat, event.keyCode != 53, isReturn || !event.modifierFlags.contains(.command) { onInput?() }
        super.keyDown(with: event)
    }

    override func load(_ request: URLRequest) -> WKNavigation? { opening { super.load(request) } }
    override func loadFileURL(_ url: URL, allowingReadAccessTo readAccessURL: URL) -> WKNavigation? {
        opening { super.loadFileURL(url, allowingReadAccessTo: readAccessURL) }
    }

    /// Hop is starting a load, and doesn't have WebKit's word for it yet.
    private(set) var isOpening = false

    private func opening(_ load: () -> WKNavigation?) -> WKNavigation? {
        isOpening = true
        let navigation = load()
        isOpening = false
        onOpen?(navigation)
        return navigation
    }

    private var initialized = false
    /// Deferred wake/load work waiting for this view to enter a window and lay out.
    private var pendingWindowWork: [@MainActor () -> Void] = []
    /// Created on first pinch/smart-zoom so normal tabs pay nothing.
    private var transientZoomGuard: TransientZoomGuard?

    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frame, configuration: configuration)
        initialized = true
        Self.all.add(self)
        addTrackingArea(exitWatch)
    }

    /// Told as the pointer leaves the page, so its link pill goes with it:
    /// WebKit only says what's under the pointer while it moves over the page.
    var pointerLeft: (@MainActor () -> Void)?
    private lazy var exitWatchOwner = ExitWatch(page: self)
    private lazy var exitWatch = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                                owner: exitWatchOwner, userInfo: nil)

    private final class ExitWatch: NSResponder {
        weak var page: PageView?
        init(page: PageView) {
            self.page = page
            super.init()
        }

        required init?(coder: NSCoder) { fatalError("made in code") }

        override func mouseExited(with event: NSEvent) { page?.pointerLeft?() }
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

    override func magnify(with event: NSEvent) {
        super.magnify(with: event)
        // Hop's PDF overlay handles its own magnification if a gesture bubbles up.
        guard !isClosed, allowsMagnification, pdfViewer == nil else { return }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            pinchEnded()
        }
    }

    func pinchEnded() {
        ensureTransientZoomGuard().notePinchEnded()
    }

    override func smartMagnify(with event: NSEvent) {
        super.smartMagnify(with: event)
        guard !isClosed, allowsMagnification, pdfViewer == nil else { return }
        ensureTransientZoomGuard().noteSmartZoom()
    }

    /// Waits for an in-flight pinch or smart-zoom commit to finish its
    /// presentation update before a main-frame navigation can swap processes.
    func waitForTransientZoom() async {
        await transientZoomGuard?.waitIfNeeded()
    }

    func cancelTransientZoom() {
        transientZoomGuard?.cancel()
    }

    private func ensureTransientZoomGuard() -> TransientZoomGuard {
        if let transientZoomGuard { return transientZoomGuard }
        let zoomGuard = TransientZoomGuard { [weak self] done in
            guard let self, !self.isClosed else { done(); return }
            Self.afterNextPresentationUpdate(on: self, done)
        }
        zoomGuard.onSettled = { [weak self] in
            guard let self, !self.isClosed else { return }
            (self.navigationDelegate as? TabController)?.magnificationSettled()
        }
        transientZoomGuard = zoomGuard
        return zoomGuard
    }

    /// Calls `done` after the web process finishes its next presentation
    /// update. Outside WebKit's public interface, so asked for before use.
    static func afterNextPresentationUpdate(on webView: WKWebView, _ done: @escaping @MainActor () -> Void) {
        let selector = NSSelectorFromString("_doAfterNextPresentationUpdate:")
        let suspended = NSSelectorFromString("_isSuspended")
        let closed = NSSelectorFromString("_isClosed")
        guard webView.responds(to: selector),
              !(webView.responds(to: suspended) && (webView.value(forKey: "_isSuspended") as? Bool == true)),
              !(webView.responds(to: closed) && (webView.value(forKey: "_isClosed") as? Bool == true)) else {
            done()
            return
        }
        typealias Flush = @convention(c) (AnyObject, Selector, @escaping @convention(block) () -> Void) -> Void
        let call = unsafeBitCast(webView.method(for: selector), to: Flush.self)
        call(webView, selector) {
            if Thread.isMainThread {
                MainActor.assumeIsolated { done() }
            } else {
                DispatchQueue.main.async { MainActor.assumeIsolated { done() } }
            }
        }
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

    /// Hop's JSON viewer, mounted directly inside this page view like the PDF one.
    var jsonViewer: JSONViewerContainer? {
        didSet {
            guard oldValue !== jsonViewer else { return }
            oldValue?.detach()
            if let jsonViewer {
                jsonViewer.frame = bounds
                addSubview(jsonViewer, positioned: .above, relativeTo: nil)
                jsonViewer.applyMode()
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
        if let viewer = jsonViewer, subview !== viewer, subviews.last !== viewer {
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

    /// What the page last said was selected as a right-click menu opened,
    /// and when (see MenuSelection). Only what it said just now is for the
    /// menu opening: a page may show a menu of its own instead.
    var menuSelection: (text: String, at: Date)?

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        menuOpen = nil
        let controller = navigationDelegate as? TabController
        Self.arrange(menu, target: self, offersPrivate: !isPrivate,
                     search: (controller?.searchEngine ?? .google, takeMenuSelection()))
        Self.addPageCommands(to: menu, target: self, translated: controller?.isTranslated ?? false)
        #if DEBUG
        Self.openMenu = menu
        #endif
    }

    #if DEBUG
    /// The right-click menu on screen, for UI scripts to pick from.
    static weak var openMenu: NSMenu?
    #endif

    /// What the page said was selected for the menu opening now, if it said
    /// so just now; only once.
    func takeMenuSelection() -> String? {
        defer { menuSelection = nil }
        guard let menuSelection, Date.now.timeIntervalSince(menuSelection.at) < 2 else { return nil }
        return menuSelection.text
    }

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

    /// "Search with …": the selection, in a new tab in front.
    @objc func searchSelection(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        (navigationDelegate as? TabController)?.search(text)
    }

    @objc func pageCommand(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let command = PageCommand(rawValue: raw) else { return }
        (navigationDelegate as? TabController)?.perform(command)
    }

    /// Swaps WebKit's items for Hop's, in their place. "New Tab" opens it
    /// behind the page, as ⌘-click does. WebKit's plain "Open Link" goes: a
    /// click does that, and other browsers leave it out too. WebKit's
    /// "Search with Google" hands the selection to macOS, which searches in
    /// the default browser; Hop's searches here, with the engine in Settings,
    /// for the text the page said was selected. Without that, WebKit's stays.
    static func arrange(_ menu: NSMenu, target: PageView?, offersPrivate: Bool,
                        search: (engine: SearchEngine, selection: String?) = (.google, nil)) {
        if let openLink = menu.items.first(where: { $0.identifier?.rawValue == "WKMenuItemIdentifierOpenLink" }) {
            menu.removeItem(openLink)
        }
        if let searchWeb = menu.items.first(where: { $0.identifier?.rawValue == "WKMenuItemIdentifierSearchWeb" }),
           let selection = search.selection, search.engine.url(for: selection) != nil {
            let index = menu.index(of: searchWeb)
            menu.removeItem(searchWeb)
            let item = NSMenuItem(title: "Search with \(search.engine.name)", action: #selector(searchSelection(_:)), keyEquivalent: "")
            item.target = target
            item.representedObject = selection
            menu.insertItem(item, at: index)
        }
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

/// Keeps a main-frame navigation from committing a WebKit process swap while
/// a pinch or smart-zoom's `commitTransientZoom` presentation callback is
/// still in flight. WebKit detaches `RemoteLayerTreeHost` before cancelling
/// pending presentation callbacks during a navigation swap, which crashes in
/// `RemoteLayerTreeHost::layerForID` if that callback is still queued.
///
/// This narrows the window without disabling pinch-to-zoom; it cannot cover a
/// gesture that ends *after* `decidePolicyForNavigationResponse` has already
/// allowed the load and before `commitProvisionalPage` arrives.
@MainActor
final class TransientZoomGuard {
    /// Covers WebKit's 250 ms snap animation plus margin for its completion
    /// block to enqueue `callAfterNextPresentationUpdate`.
    var pinchSettleDelay: Duration = .milliseconds(350)
    /// Upper bound on waiting for the web process to answer a presentation
    /// flush. Wide enough for a momentarily busy page (when the callback is
    /// most likely still pending) while bounding a hung or off-screen page.
    var flushTimeout: Duration = .milliseconds(750)
    /// Hard cap on how long any single navigation waits, even under repeated
    /// back-to-back zooms.
    var maxWait: Duration = .milliseconds(1500)

    private var settleDeadline: ContinuousClock.Instant?
    private var needsPostCommitPass = false
    private var settleTask: Task<Void, Never>?
    private var cancelFlush: (() -> Void)?
    private var waiters: [(id: UUID, wake: @MainActor () -> Void)] = []
    private var closed = false
    private let flushPresentation: (@escaping @MainActor () -> Void) -> Void
    /// Read the final scale only once WebKit has finished snapping to it.
    var onSettled: (() -> Void)?

    init(flushPresentation: @escaping (@escaping @MainActor () -> Void) -> Void) {
        self.flushPresentation = flushPresentation
    }

    #if DEBUG
    /// Whether a settle pass is active; exposed for tests.
    var isPendingForTesting: Bool { settleTask != nil }
    #endif

    func notePinchEnded() {
        noteCommit(after: pinchSettleDelay, needsPostCommitPass: false)
    }

    func noteSmartZoom() {
        // Smart zoom doesn't call `commitTransientZoom` until the web process
        // replies to `CollectGeometryForSmartMagnificationGesture`. Flush once
        // right away (ordered behind that geometry reply on the same FIFO IPC
        // stream), then wait out the 250 ms snap animation and flush again.
        noteCommit(after: .zero, needsPostCommitPass: true)
    }

    private func noteCommit(after delay: Duration, needsPostCommitPass: Bool) {
        guard !closed else { return }
        if needsPostCommitPass { self.needsPostCommitPass = true }
        let target = ContinuousClock.now + delay
        if let existing = settleDeadline {
            if target > existing { settleDeadline = target }
        } else {
            settleDeadline = target
        }
        guard settleTask == nil else { return }
        settleTask = Task { @MainActor [weak self] in
            await self?.runSettleLoop()
        }
    }

    private func runSettleLoop() async {
        defer {
            settleDeadline = nil
            needsPostCommitPass = false
            settleTask = nil
            wakeAllWaiters()
        }
        while !closed && !Task.isCancelled {
            guard let deadline = settleDeadline else { return }
            if ContinuousClock.now < deadline {
                try? await Task.sleep(until: deadline, clock: .continuous)
                continue
            }
            let flushedFor = deadline
            let hadPostCommitPass = needsPostCommitPass
            needsPostCommitPass = false
            let completed = await flushWithTimeout()
            if closed || Task.isCancelled { return }
            if !completed {
                // On a flush timeout, don't burn a second pass on a hung web
                // process unless a newer zoom arrived while we waited.
                if settleDeadline == flushedFor && !needsPostCommitPass { return }
                continue
            }
            if hadPostCommitPass {
                // Pass 1 proved the smart-zoom geometry reply was handled and
                // WebKit's 250 ms snap animation has now started.
                let next = ContinuousClock.now + pinchSettleDelay
                if settleDeadline == nil || next > settleDeadline! {
                    settleDeadline = next
                }
                continue
            }
            if settleDeadline == flushedFor && !needsPostCommitPass {
                onSettled?()
                return
            }
        }
    }

    /// Returns `true` if the presentation callback completed before `flushTimeout`.
    private func flushWithTimeout() async -> Bool {
        let timeout = flushTimeout
        let flush = flushPresentation
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            var resumed = false
            var timer: Task<Void, Never>?
            let finish: @MainActor (Bool) -> Void = { [weak self] completed in
                guard !resumed else { return }
                resumed = true
                timer?.cancel()
                timer = nil
                self?.cancelFlush = nil
                continuation.resume(returning: completed)
            }
            cancelFlush = { finish(false) }
            flush { finish(true) }
            if !resumed {
                timer = Task { @MainActor in
                    try? await Task.sleep(for: timeout)
                    finish(false)
                }
            }
        }
    }

    /// Waits for any in-flight transient zoom commit to drain its presentation
    /// callback, bounded by `maxWait`. Returns immediately when idle.
    func waitIfNeeded() async {
        guard !closed, settleTask != nil else { return }
        let deadline = ContinuousClock.now + maxWait
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let id = UUID()
            var resumed = false
            var timer: Task<Void, Never>?
            let wake: @MainActor () -> Void = { [weak self] in
                guard !resumed else { return }
                resumed = true
                timer?.cancel()
                timer = nil
                self?.waiters.removeAll { $0.id == id }
                continuation.resume()
            }
            if closed || settleTask == nil {
                wake()
                return
            }
            waiters.append((id, wake))
            timer = Task { @MainActor in
                try? await Task.sleep(until: deadline, clock: .continuous)
                wake()
            }
        }
    }

    func cancel() {
        closed = true
        settleDeadline = nil
        needsPostCommitPass = false
        settleTask?.cancel()
        settleTask = nil
        let pendingFlush = cancelFlush
        cancelFlush = nil
        pendingFlush?()
        wakeAllWaiters()
    }

    private func wakeAllWaiters() {
        let pending = waiters.map(\.wake)
        waiters.removeAll()
        pending.forEach { $0() }
    }
}

extension WKWebView {
    /// The address of the page on screen; nil before the first one. `url`
    /// is already the next page's while that one loads. Outside WebKit's
    /// public interface, so asked for before use; the history's is the
    /// nearest without it.
    var shownURL: URL? {
        guard responds(to: NSSelectorFromString("_committedURL")) else { return backForwardList.currentItem?.url }
        return value(forKey: "_committedURL") as? URL
    }

    /// Whose page is on screen: `shownURL`, but for Hop's card for a page that
    /// can't be opened, the address it names.
    var shownAddress: URL? { shownURL == PageError.cardURL ? (self as? PageView)?.failedURL : shownURL }
}

nonisolated extension URL {
    static let blank = URL(string: "about:blank")!
}
