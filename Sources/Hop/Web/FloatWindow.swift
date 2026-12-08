import AppKit
import WebKit

/// Hop's floating video window. The page whose video floats moves in
/// here, at the size it had in its tab (so nothing on it shifts), and the
/// window shows only the part its video fills, scaled to the window. The
/// page goes on drawing its video itself, protected films included.
///
/// Unlike macOS's own floating window it goes wherever it's dragged
/// (nothing snaps), resizes from any edge or corner at the video's shape,
/// and comes back where it was left. It floats over every space, full
/// screen ones included, never takes the keys, and stays when Hop is
/// hidden. Its buttons: close (the video pauses and goes back to its
/// page), back to the tab, play or pause, and sound. A double-click goes
/// back to the tab too.
@MainActor
final class FloatWindow: NSObject {
    static let shared = FloatWindow()

    /// The page whose video floats, and the tab it's from.
    private(set) weak var page: WKWebView?
    private(set) weak var tab: BrowserTab?
    /// The window the page floated from (a Little Hop window's, say), to go back to.
    private(set) weak var origin: NSWindow?
    private(set) var picture: FloatingVideo.Picture?
    private var tracker: Timer?
    private var measuring = false
    /// Measures in a row that found no video: the window waits a little
    /// for a page replacing its video (the next episode) before closing.
    private var missing = 0
    /// A player in a frame, paused by the window's button: its page's
    /// media held (see playPause).
    private var suspended = false
    private lazy var panel = FloatPanel(owner: self)

    /// Where the window was left, for the next one.
    private static let savedKey = "FloatWindowFrame"

    private override init() {
        super.init()
        #if DEBUG
        // Each test run starts from nothing (window places aren't in the
        // throwaway data folder).
        if ProcessInfo.processInfo.environment["HOP_DATA_DIR"]?.isEmpty == false {
            UserDefaults.standard.removeObject(forKey: Self.savedKey)
        }
        #endif
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    /// The window, for tests.
    var window: NSWindow? { page == nil ? nil : panel }

    func holds(_ webView: WKWebView?) -> Bool {
        guard let webView else { return false }
        return page === webView
    }

    /// The video's shape, width over height.
    var aspect: CGFloat { picture?.aspect ?? 16 / 9 }

    // MARK: - Floating and coming back

    /// `tab`'s page into the window, showing `picture`'s video. Another
    /// video floating already pauses and goes back to its own page: one at
    /// a time. `near`: the browser window, whose screen a first window
    /// goes on.
    func float(_ tab: BrowserTab, page: WKWebView, picture: FloatingVideo.Picture, near window: NSWindow?) {
        // Never rip a page out of WebKit's HTML5 fullscreen window.
        guard page.fullscreenState == .notInFullscreen else { return }
        if let current = self.page, current !== page { end(pausing: true) }
        let first = self.page == nil
        if let from = page.window, !(from is FloatPanel) { origin = from } else if first { origin = window }
        // The page lets go of the keys before it leaves (see Browser.teardown).
        if let owner = page.window, let responder = owner.firstResponder as? NSView,
           responder === page || responder.isDescendant(of: page) {
            owner.makeFirstResponder(nil)
        }
        // At the size it had in its tab (its pane's), so the page lays out as it did.
        let size = page.frame.width > 100 && page.frame.height > 100 ? page.frame.size : CGSize(width: 1280, height: 800)
        self.page = page
        self.tab = tab
        missing = 0
        suspended = false
        page.frame = NSRect(origin: .zero, size: size)
        page.autoresizingMask = []
        if page.superview !== panel.stage { panel.stage.addSubview(page) }
        if first {
            let screens = NSScreen.screens.map(\.visibleFrame)
            let home = (window?.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
            panel.setFrame(FloatGeometry.placed(saved: Self.saved, aspect: picture.aspect, home: home, screens: screens),
                           display: false)
        }
        show(picture, reshaping: !first)
        tab.videoFloating = true
        MediaCoordinator.shared.settleKeepAwake(for: tab)
        if first {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                panel.animator().alphaValue = 1
            }
        }
        startMeasuring()
    }

    /// The video back into its page, and the page back to its tab (which
    /// shows it again if it's on screen). `pausing`: the close button.
    func end(pausing: Bool = false) {
        guard let page else { return }
        let tab = self.tab
        stopMeasuring()
        if pausing {
            page.evaluateJavaScript(FloatingVideo.control(.pause), in: nil, in: .defaultClient) { _ in }
        }
        // A player in a frame paused by the window's button stays paused back
        // in its page: paused for real, then let go of.
        if suspended || pausing {
            let held = suspended
            suspended = false
            page.pauseAllMediaPlayback { if held { page.setAllMediaPlaybackSuspended(false) {} } }
        }
        page.evaluateJavaScript(FloatingVideo.release, in: nil, in: .defaultClient) { _ in }
        save()
        self.page = nil
        self.tab = nil
        picture = nil
        panel.surface.endGesture()
        panel.orderOut(nil)
        page.removeFromSuperview()
        tab?.videoFloating = false
        if let tab { MediaCoordinator.shared.settleKeepAwake(for: tab) }
    }

    /// Resumes an iframe-suspended float if the page started playing audio again
    /// (for example via AirPods or hardware media keys).
    func audioStarted(on webView: WKWebView) {
        guard page === webView, suspended else { return }
        suspended = false
        webView.setAllMediaPlaybackSuspended(false) {}
        if let picture {
            panel.surface.controls.update(paused: picture.inFrame ? false : picture.paused,
                                          muted: picture.muted, inFrame: picture.inFrame)
        }
    }

    // MARK: - Buttons

    func close() { end(pausing: true) }

    /// To the tab the video came from, wherever it is now, and the video
    /// back into its page.
    func backToTab() {
        guard let page, let tab else { return }
        if let browser = Browser.owning(page) {
            browser.returnFloatingVideo(of: tab)
        } else {
            end()
        }
    }

    func playPause() {
        guard let page, let picture else { return }
        guard picture.inFrame else { return send(.playPause) }
        // A player in a frame: out of the scripts' reach, so the page's
        // media are held, and let go.
        suspended.toggle()
        page.setAllMediaPlaybackSuspended(suspended) {}
        panel.surface.controls.update(paused: suspended, muted: false, inFrame: true)
    }

    func toggleSound() { send(.mute) }
    func skipBack() { send(.skipBack) }
    func skipForward() { send(.skipForward) }

    func refreshNow() { measure() }

    private func send(_ control: FloatingVideo.Control) {
        guard let page else { return }
        Task { [weak self] in
            _ = await FloatingVideo.run(FloatingVideo.control(control), in: page)
            self?.measure()
        }
    }

    // MARK: - Following the video

    private func startMeasuring() {
        tracker?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.measure() }
        }
        timer.tolerance = 0.2
        tracker = timer
    }

    private func stopMeasuring() {
        tracker?.invalidate()
        tracker = nil
    }

    /// Where the video is in its page now: it moves (the page laid out
    /// again), changes shape, pauses. A page that no longer has it gets a
    /// moment to bring another (the next episode), then the window closes.
    private func measure() {
        guard let page, !measuring else { return }
        measuring = true
        Task { [weak self] in
            var answer = await FloatingVideo.run(FloatingVideo.track, in: page)
            if answer == "gone" {
                answer = await FloatingVideo.run(FloatingVideo.pick(byHand: false, audible: page.isPlayingAudio), in: page)
            }
            guard let self else { return }
            self.measuring = false
            guard self.page === page else { return }
            if let picture = FloatingVideo.Picture(answer) {
                self.missing = 0
                self.show(picture, reshaping: true)
            } else {
                // Gone, hidden or out of view: kept in view where it can be, and
                // otherwise the window closes after a few seconds.
                self.missing += 1
                if self.missing >= 4 { self.end() }
            }
        }
    }

    private func show(_ picture: FloatingVideo.Picture, reshaping: Bool) {
        let old = self.picture
        self.picture = picture
        guard let page else { return }
        panel.stage.crop = picture.crop(inViewOf: page.frame.width)
        panel.surface.controls.update(paused: picture.inFrame ? suspended : picture.paused, muted: picture.muted,
                                      inFrame: picture.inFrame)
        // A new shape only: a video's sharpness changing (a stream adapting)
        // keeps its shape, and the window keeps its size.
        if reshaping, let old, FloatGeometry.shapeChanged(old.aspect, picture.aspect), !panel.surface.isDragging,
           let visible = (panel.screen ?? NSScreen.main)?.visibleFrame {
            panel.setFrame(FloatGeometry.reshaped(panel.frame, aspect: picture.aspect, in: visible), display: true)
        }
    }

    // MARK: - Where it is

    private static var saved: CGRect? {
        UserDefaults.standard.string(forKey: savedKey).map(NSRectFromString).flatMap { $0.width > 0 ? $0 : nil }
    }

    /// Remembers where the window is, for the next video.
    func save() {
        guard page != nil else { return }
        UserDefaults.standard.set(NSStringFromRect(panel.frame), forKey: Self.savedKey)
    }

    /// A move or resize ended: the window stays where it was put, unless
    /// it was left mostly off the screens.
    func settled() {
        let kept = FloatGeometry.kept(panel.frame, on: NSScreen.screens.map(\.visibleFrame))
        if kept != panel.frame { panel.setFrame(kept, display: true) }
        save()
    }

    /// A monitor unplugged: the window comes onto one that's left.
    @objc private func screensChanged() {
        guard page != nil else { return }
        settled()
    }
}

// MARK: - The window

/// Borderless, over everything, everywhere; never takes the keys or brings
/// Hop forward.
final class FloatPanel: NSPanel {
    let surface: FloatSurface
    var stage: FloatStage { surface.stage }

    init(owner: FloatWindow) {
        surface = FloatSurface(owner: owner)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 420, height: 236),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        canHide = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovable = false
        animationBehavior = .none
        isExcludedFromWindowsMenu = true
        title = "Picture in Picture"
        contentView = surface
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Shows the part of the page its video fills: its bounds are that part,
/// so the page, at its own size, is scaled and moved to fill the window.
final class FloatStage: NSView {
    /// The video's part of the page, in the page's points from its top left.
    var crop: CGRect = .zero {
        didSet { if crop != oldValue { apply() } }
    }

    override var isFlipped: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        apply()
    }

    private func apply() {
        let bounds = FloatGeometry.stageBounds(crop: crop, size: frame.size)
        guard bounds.width > 0, bounds.height > 0 else { return }
        if self.bounds != bounds { self.bounds = bounds }
    }

    /// The page never gets the pointer: the window's own handling has it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The window's content: the page's video, the buttons over it, and
/// moving and resizing by hand.
final class FloatSurface: NSView {
    let stage = FloatStage()
    let controls: FloatControls
    private weak var owner: FloatWindow?

    private enum Gesture {
        case move(start: NSPoint, origin: NSPoint)
        case resize(edge: FloatGeometry.Edge, start: NSPoint, frame: NSRect)
    }
    private var gesture: Gesture?
    private var moved = false
    var isDragging: Bool { gesture != nil && moved }

    init(owner: FloatWindow) {
        self.owner = owner
        controls = FloatControls(owner: owner)
        super.init(frame: NSRect(x: 0, y: 0, width: 420, height: 236))
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        stage.frame = bounds
        stage.autoresizingMask = [.width, .height]
        addSubview(stage)
        controls.frame = bounds
        controls.autoresizingMask = [.width, .height]
        addSubview(controls)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Picture in Picture")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    /// The buttons where they are (while they show), this view anywhere
    /// else: the page under it never gets a click.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let superview else { return nil }
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if FloatGeometry.edge(at: local, in: bounds.size).isEmpty,
           let button = controls.hitTest(local) {
            return button
        }
        return self
    }

    // MARK: Pointer

    override func mouseEntered(with event: NSEvent) { pointerMoved(event) }
    override func mouseMoved(with event: NSEvent) { pointerMoved(event) }

    override func mouseExited(with event: NSEvent) {
        if gesture == nil { NSCursor.arrow.set() }
        controls.hide(after: 0.4)
    }

    private func pointerMoved(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if gesture == nil { cursor(for: FloatGeometry.edge(at: point, in: bounds.size)).set() }
        let wasShown = controls.isShown
        controls.show()
        if !wasShown { owner?.refreshNow() }
    }

    private func cursor(for edge: FloatGeometry.Edge) -> NSCursor {
        let position: NSCursor.FrameResizePosition
        switch edge {
        case [.top, .left]: position = .topLeft
        case [.top, .right]: position = .topRight
        case [.bottom, .left]: position = .bottomLeft
        case [.bottom, .right]: position = .bottomRight
        case .top: position = .top
        case .bottom: position = .bottom
        case .left: position = .left
        case .right: position = .right
        default: return .arrow
        }
        return NSCursor.frameResize(position: position, directions: .all)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        if event.clickCount == 2 {
            gesture = nil
            owner?.backToTab()
            return
        }
        let start = window.convertPoint(toScreen: event.locationInWindow)
        let edge = FloatGeometry.edge(at: convert(event.locationInWindow, from: nil), in: bounds.size)
        gesture = edge.isEmpty ? .move(start: start, origin: window.frame.origin) : .resize(edge: edge, start: start, frame: window.frame)
        moved = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let gesture else { return }
        let now = window.convertPoint(toScreen: event.locationInWindow)
        switch gesture {
        case let .move(start, origin):
            moved = moved || hypot(now.x - start.x, now.y - start.y) > 1
            window.setFrameOrigin(NSPoint(x: (origin.x + now.x - start.x).rounded(), y: (origin.y + now.y - start.y).rounded()))
        case let .resize(edge, start, frame):
            moved = true
            let aspect = owner?.aspect ?? 16 / 9
            let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? frame
            let resized = FloatGeometry.resized(frame, edge: edge, by: CGVector(dx: now.x - start.x, dy: now.y - start.y),
                                                aspect: aspect, widths: FloatGeometry.widths(aspect: aspect, in: visible))
            window.setFrame(resized, display: true)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let wasMoved = moved
        endGesture()
        if wasMoved { owner?.settled() }
    }

    func endGesture() {
        gesture = nil
        moved = false
    }
}

/// The buttons, shown while the pointer is over the window.
final class FloatControls: NSView {
    private weak var owner: FloatWindow?
    private let shade = CAGradientLayer()
    let closeButton: FloatButton
    let backButton: FloatButton
    let playButton: FloatButton
    let soundButton: FloatButton
    let skipBackButton: FloatButton
    let skipForwardButton: FloatButton
    private var inFrame = false
    private var hiding: DispatchWorkItem?

    init(owner: FloatWindow) {
        self.owner = owner
        closeButton = FloatButton(symbol: "xmark", label: "Close", size: 26, pointSize: 11) { [weak owner] in owner?.close() }
        backButton = FloatButton(symbol: "pip.exit", label: "Back to Tab", size: 26, pointSize: 12) { [weak owner] in owner?.backToTab() }
        playButton = FloatButton(symbol: "pause.fill", label: "Pause", size: 46, pointSize: 20) { [weak owner] in owner?.playPause() }
        soundButton = FloatButton(symbol: "speaker.wave.2.fill", label: "Mute", size: 26, pointSize: 11) { [weak owner] in owner?.toggleSound() }
        skipBackButton = FloatButton(symbol: "gobackward.10", label: "Back 10 Seconds", size: 30, pointSize: 13) { [weak owner] in owner?.skipBack() }
        skipForwardButton = FloatButton(symbol: "goforward.10", label: "Forward 10 Seconds", size: 30, pointSize: 13) { [weak owner] in owner?.skipForward() }
        super.init(frame: NSRect(x: 0, y: 0, width: 420, height: 236))
        wantsLayer = true
        shade.colors = [NSColor.black.withAlphaComponent(0.45).cgColor, NSColor.black.withAlphaComponent(0.05).cgColor,
                        NSColor.black.withAlphaComponent(0.05).cgColor, NSColor.black.withAlphaComponent(0.45).cgColor]
        shade.locations = [0, 0.3, 0.7, 1]
        layer?.addSublayer(shade)
        [closeButton, backButton, playButton, soundButton, skipBackButton, skipForwardButton].forEach(addSubview)
        alphaValue = 0
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var isShown: Bool { alphaValue > 0.5 }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shade.frame = bounds
        CATransaction.commit()
        let inset: CGFloat = 8
        closeButton.setFrameOrigin(NSPoint(x: inset, y: bounds.height - inset - closeButton.frame.height))
        backButton.setFrameOrigin(NSPoint(x: bounds.width - inset - backButton.frame.width, y: bounds.height - inset - backButton.frame.height))
        soundButton.setFrameOrigin(NSPoint(x: bounds.width - inset - soundButton.frame.width, y: inset))
        let playX = (bounds.width - playButton.frame.width) / 2
        let playY = (bounds.height - playButton.frame.height) / 2
        playButton.setFrameOrigin(NSPoint(x: playX, y: playY))
        let skipGap: CGFloat = 18
        let skipY = (bounds.height - skipBackButton.frame.height) / 2
        skipBackButton.setFrameOrigin(NSPoint(x: playX - skipGap - skipBackButton.frame.width, y: skipY))
        skipForwardButton.setFrameOrigin(NSPoint(x: playX + playButton.frame.width + skipGap, y: skipY))
        let hideSkip = inFrame || bounds.width < 280
        skipBackButton.isHidden = hideSkip
        skipForwardButton.isHidden = hideSkip
    }

    /// Only a button takes a click (see FloatSurface.hitTest), and only while they show.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isShown else { return nil }
        let hit = super.hitTest(point)
        return hit is FloatButton ? hit : (hit?.superview as? FloatButton)
    }

    /// `inFrame`: a player in a frame, whose sound the window can't reach.
    func update(paused: Bool, muted: Bool, inFrame: Bool = false) {
        self.inFrame = inFrame
        playButton.set(symbol: paused ? "play.fill" : "pause.fill", label: paused ? "Play" : "Pause")
        soundButton.set(symbol: muted ? "speaker.slash.fill" : "speaker.wave.2.fill", label: muted ? "Unmute" : "Mute")
        soundButton.isHidden = inFrame
        let hideSkip = inFrame || bounds.width < 280
        skipBackButton.isHidden = hideSkip
        skipForwardButton.isHidden = hideSkip
    }

    func show() {
        hiding?.cancel()
        if alphaValue < 1 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                animator().alphaValue = 1
            }
        }
        hide(after: 2.5)
    }

    func hide(after delay: TimeInterval) {
        hiding?.cancel()
        let work = DispatchWorkItem { [weak self] in
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                self?.animator().alphaValue = 0
            }
        }
        hiding = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}

/// A round button on the video: a symbol on a dark disc.
final class FloatButton: NSView {
    private let image = NSImageView()
    private let action: () -> Void
    private let pointSize: CGFloat
    private var pressed = false { didSet { layer?.backgroundColor = NSColor.black.withAlphaComponent(pressed ? 0.7 : 0.45).cgColor } }

    init(symbol: String, label: String, size: CGFloat, pointSize: CGFloat, action: @escaping () -> Void) {
        self.action = action
        self.pointSize = pointSize
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        layer?.cornerRadius = size / 2
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        image.frame = bounds
        image.autoresizingMask = [.width, .height]
        image.imageScaling = .scaleNone
        image.contentTintColor = .white
        addSubview(image)
        set(symbol: symbol, label: label)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private(set) var symbol = ""

    func set(symbol: String, label: String) {
        guard symbol != self.symbol else { return }
        self.symbol = symbol
        image.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: pointSize, weight: .semibold))
        setAccessibilityLabel(label)
        toolTip = label
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { !isHidden && frame.contains(point) ? self : nil }

    override func mouseDown(with event: NSEvent) { pressed = true }

    override func mouseDragged(with event: NSEvent) {
        pressed = bounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        if inside { action() }
    }

    override func accessibilityPerformPress() -> Bool {
        action()
        return true
    }
}
