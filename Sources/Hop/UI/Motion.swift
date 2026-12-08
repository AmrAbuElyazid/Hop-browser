import AppKit
import SwiftUI

/// One small vocabulary of springs and tactile press-give across Hop's chrome.
/// Respects macOS Reduce Motion (disabling springs/scales while keeping short
/// fades) and Low Power / high thermal states (simplifying springs to ease-out).
enum Motion {
    nonisolated(unsafe) static var testReduceMotion: Bool?
    nonisolated(unsafe) static var testLowPower: Bool?

    static var reduced: Bool {
        testReduceMotion ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Low Power Mode or thermal >= .serious: springs simplify to a short ease-out.
    static var light: Bool {
        (testLowPower ?? ProcessInfo.processInfo.isLowPowerModeEnabled)
            || ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    /// Big things moving between places (sidebar reorder, favorites grid).
    static var glide: Animation? {
        reduced ? nil : light ? .easeOut(duration: 0.16) : .spring(response: 0.34, dampingFraction: 0.82)
    }

    /// Arrivals, row releases, overlays settling in.
    static var settle: Animation? {
        reduced ? nil : light ? .easeOut(duration: 0.16) : .spring(response: 0.30, dampingFraction: 0.86)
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
/// Place after `.background(...)` and before `.contentShape(...)`, tap/drag
/// gestures, `.onGeometryChange`, and `.testLabel` so reported frames stay full size.
struct PressGive: ViewModifier {
    let depth: CGFloat
    var enabled: Bool = true
    var bouncy: Bool = false
    @GestureState private var pressed = false

    func body(content: Content) -> some View {
        let active = pressed && enabled
        content
            .scaleEffect(Motion.giveScale(pressed: active, depth: depth))
            .animation(active ? Motion.quick : (bouncy ? Motion.pop : Motion.settle), value: active)
            .contentShape(Rectangle())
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
            .scaleEffect(Motion.giveScale(pressed: pressed, depth: scale))
            .animation(pressed ? Motion.quick : Motion.pop, value: pressed)
    }
}
