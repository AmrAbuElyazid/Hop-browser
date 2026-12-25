import AppKit
import SwiftUI

/// Observes live macOS accessibility, Low Power Mode, and thermal state changes
/// so views reading `Motion.reduced` or `Motion.light` update immediately.
@Observable
final class MotionState {
    static let shared = MotionState()

    private(set) var reduced: Bool
    private(set) var lowPower: Bool
    private(set) var hot: Bool

    private init() {
        reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            }
        }
        NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            }
        }
        NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
            }
        }
    }
}

/// One small vocabulary of springs and tactile press-give across Hop's chrome.
/// Respects macOS Reduce Motion (disabling springs/scales while keeping short
/// fades) and Low Power / high thermal states (simplifying springs to ease-out).
enum Motion {
    nonisolated(unsafe) static var testReduceMotion: Bool?
    nonisolated(unsafe) static var testLowPower: Bool?

    static var reduced: Bool {
        testReduceMotion ?? MotionState.shared.reduced
    }

    /// Low Power Mode or thermal >= .serious: springs simplify to a short ease-out.
    static var light: Bool {
        testLowPower ?? (MotionState.shared.lowPower || MotionState.shared.hot)
    }

    /// Big things moving between places (sidebar reorder, favorites grid).
    static var glide: Animation? {
        reduced ? nil : light ? .easeOut(duration: 0.16) : .spring(response: 0.34, dampingFraction: 0.82)
    }

    /// Arrivals, row releases, overlays settling in.
    static var settle: Animation? {
        reduced ? nil : light ? .easeOut(duration: 0.16) : .spring(response: 0.30, dampingFraction: 0.86)
    }

    /// The window's own parts moving over: the sidebar, split panes, Peek,
    /// a download's card.
    static func slide(_ duration: TimeInterval) -> Animation? {
        reduced ? nil : light ? .easeOut(duration: 0.16) : .snappy(duration: duration)
    }

    /// Selection pills and keyboard moves.
    static var snap: Animation? {
        reduced ? nil : light ? .easeOut(duration: 0.12) : .spring(response: 0.22, dampingFraction: 0.90)
    }

    /// Small tactile things: tiles, dots, icon buttons.
    static var pop: Animation? {
        reduced ? nil : light ? .easeOut(duration: 0.16) : .spring(response: 0.32, dampingFraction: 0.66)
    }

    /// Press-down and quick fades.
    static var quick: Animation? {
        reduced ? nil : .easeOut(duration: 0.12)
    }

    /// Short fade Apple keeps even under Reduce Motion.
    static var fade: Animation { .easeOut(duration: 0.14) }

    static func giveScale(pressed: Bool, depth: CGFloat) -> CGFloat {
        pressed && !reduced ? depth : 1
    }

    enum Give {
        static let row: CGFloat = 0.98
        static let tile: CGFloat = 0.93
        static let icon: CGFloat = 0.85
        static let dot: CGFloat = 0.75
    }
}

/// Subtle tactile press-down give for non-Button sidebar rows and tiles.
/// Place AFTER `.contentShape(...)` and `.onTapGesture` (so `.simultaneousGesture`
/// shares clicks with the tap inside rather than swallowing taps outside) and
/// BEFORE `.onHover`, `.contextMenu`, `.onGeometryChange`, and `.testLabel` so
/// reported frames stay full size. Uses scoped `.animation(_:body:)` so the
/// spring never leaks into sibling state changes on mouse-up.
struct PressGive: ViewModifier {
    let depth: CGFloat
    var enabled: Bool = true
    var bouncy: Bool = false
    @GestureState private var pressed = false

    func body(content: Content) -> some View {
        let active = pressed && enabled
        content
            .animation(active ? Motion.quick : (bouncy ? Motion.pop : Motion.settle)) { view in
                view.scaleEffect(Motion.giveScale(pressed: active, depth: depth))
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .updating($pressed) { _, state, _ in state = true }
            )
    }
}

extension View {
    func pressGive(_ depth: CGFloat, enabled: Bool = true, bouncy: Bool = false) -> some View {
        modifier(PressGive(depth: depth, enabled: enabled, bouncy: bouncy))
    }
}

/// Tactile press-down spring for icon buttons and space dots.
struct PressableIconStyle: ButtonStyle {
    let scale: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        configuration.label
            .animation(pressed ? Motion.quick : Motion.pop) { view in
                view.scaleEffect(Motion.giveScale(pressed: pressed, depth: scale))
            }
    }
}
