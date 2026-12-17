import AppKit
import SwiftUI

/// ⌘Q quits only when held, or pressed twice: one press on its own shows
/// how, so a slip of the finger doesn't close every tab. Hop › Quit, the
/// Dock and logging out still quit at once. Settings › General turns it off.
enum QuitGuard {
    /// Whether ⌘Q waits (the first window's library sets it from settings).
    static var isOn = true
    /// How long ⌘Q is held to quit.
    static let holdTime: TimeInterval = 0.8
    /// How long after a press the next one quits.
    static let againTime: TimeInterval = 2

    @Observable
    final class Model {
        enum Phase: Equatable {
            case idle
            /// ⌘Q is down, since then.
            case holding(Date)
            /// Let go before it quit; a second press within againTime quits.
            case released
        }
        var phase: Phase = .idle
    }

    static let model = Model()

    #if DEBUG
    /// What quitting does (UI scripts check for it without quitting).
    static var quit: () -> Void = { NSApp.terminate(nil) }
    /// Keeps unit tests from flashing the HUD panel on screen.
    static var suppressHUDForTests = false
    static func takeForTests(_ event: NSEvent) -> Bool { take(event) }
    static func resetForTests() { reset() }
    #else
    private static func quit() { NSApp.terminate(nil) }
    #endif

    private static var monitor: Any?
    private static var heldKey: UInt16?
    private static var holdDone: DispatchWorkItem?
    private static var fade: DispatchWorkItem?
    private static var panel: NSPanel?

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { event in
            MainActor.assumeIsolated { take(event) } ? nil : event
        }
        // Switching away mid-press isn't holding it.
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { reset() }
        }
    }

    /// Whether the event was ⌘Q's, and so not to go on to the menu.
    private static func take(_ event: NSEvent) -> Bool {
        switch event.type {
        case .keyDown:
            guard isOn, !ShortcutRecorder.shared.isRecording,
                  Shortcut(event: event) == Shortcut("q", .command) else { return false }
            if event.isARepeat { return true }
            switch model.phase {
            case .idle: startHolding(event.keyCode)
            case .holding: break
            case .released: finish()
            }
            return true
        case .keyUp:
            if case .holding = model.phase, event.keyCode == heldKey { letGo() }
            return false
        case .flagsChanged:
            if case .holding = model.phase, !event.modifierFlags.contains(.command) { letGo() }
            return false
        default:
            return false
        }
    }

    private static func startHolding(_ key: UInt16) {
        heldKey = key
        fade?.cancel()
        model.phase = .holding(Date())
        show()
        let done = DispatchWorkItem { finish() }
        holdDone = done
        DispatchQueue.main.asyncAfter(deadline: .now() + holdTime, execute: done)
    }

    private static func letGo() {
        holdDone?.cancel()
        model.phase = .released
        let hide = DispatchWorkItem { reset() }
        fade = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + againTime, execute: hide)
    }

    private static func finish() {
        reset()
        quit()
    }

    private static func reset() {
        holdDone?.cancel()
        fade?.cancel()
        heldKey = nil
        guard model.phase != .idle else { return }
        model.phase = .idle
        hide()
    }

    // MARK: - The panel

    private static func show() {
        #if DEBUG
        if suppressHUDForTests { return }
        #endif
        let panel = panel ?? makePanel()
        self.panel = panel
        // Over the window in use, on its screen.
        let screen = NSApp.keyWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first
        if let area = screen?.visibleFrame {
            let size = panel.frame.size
            panel.setFrameOrigin(NSPoint(x: area.midX - size.width / 2, y: area.midY - size.height / 2))
        }
        panel.alphaValue = 1
        panel.orderFrontRegardless()
    }

    private static func hide() {
        guard let panel else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            panel.animator().alphaValue = 0
        } completionHandler: {
            MainActor.assumeIsolated {
                if model.phase == .idle { panel.orderOut(nil) }
            }
        }
    }

    private static func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 150),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        let host = NSHostingView(rootView: QuitHUD(model: model))
        host.frame = panel.contentLayoutRect
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
        return panel
    }

    #if DEBUG
    /// For UI scripts: "none", "holding" or "released".
    static var debugPhase: String {
        switch model.phase {
        case .idle: "none"
        case .holding: "holding"
        case .released: "released"
        }
    }
    #endif
}

/// "Hold ⌘Q to Quit", with the hold filling a bar.
private struct QuitHUD: View {
    let model: QuitGuard.Model

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 6) {
                KeyCap(text: "⌘")
                KeyCap(text: "Q")
            }
            VStack(spacing: 3) {
                Text("Hold ⌘Q to Quit")
                    .font(.system(size: 15, weight: .semibold))
                Text("or press it twice")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            TimelineView(.animation(paused: !isHolding)) { context in
                Capsule()
                    .fill(.quaternary)
                    .overlay(alignment: .leading) {
                        GeometryReader { geometry in
                            Capsule()
                                .fill(.tint)
                                .frame(width: geometry.size.width * progress(at: context.date))
                        }
                    }
                    .frame(width: 150, height: 4)
                    .clipShape(Capsule())
            }
            .opacity(isHolding ? 1 : 0)
        }
        .padding(.horizontal, 34)
        .padding(.top, 20)
        .padding(.bottom, 16)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var isHolding: Bool {
        if case .holding = model.phase { return true }
        return false
    }

    private func progress(at date: Date) -> CGFloat {
        guard case .holding(let since) = model.phase else { return 0 }
        return CGFloat(min(1, max(0, date.timeIntervalSince(since) / QuitGuard.holdTime)))
    }
}

private struct KeyCap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 20, weight: .medium, design: .rounded))
            .frame(width: 38, height: 34)
            .background(.background.opacity(0.55), in: .rect(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator, lineWidth: 0.5))
            .shadow(color: .black.opacity(0.12), radius: 0, y: 1)
    }
}
