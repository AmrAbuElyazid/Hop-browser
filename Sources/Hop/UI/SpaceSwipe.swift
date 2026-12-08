import AppKit
import SwiftUI

/// Pure resistance, commit threshold, and direction maths for sidebar space swipes.
enum SpaceSwipeMath {
    static let commitDistance: CGFloat = 70

    /// Resisted horizontal drift in points, asymptoting to ±24pt and damped at edges.
    static func drift(travel: CGFloat, canGo: Bool) -> CGFloat {
        guard travel != 0 else { return 0 }
        let sign: CGFloat = travel < 0 ? -1 : 1
        let base = sign * 24 * (1 - exp(-abs(travel) / 60))
        return canGo ? base : base * 0.35
    }

    static func committed(travel: CGFloat) -> Bool {
        abs(travel) >= commitDistance
    }

    /// +1 moving toward later spaces, -1 toward earlier spaces, 0 if equal or missing.
    static func direction(from old: UUID, to new: UUID, in spaceIDs: [UUID]) -> Int {
        guard old != new, let from = spaceIDs.firstIndex(of: old), let to = spaceIDs.firstIndex(of: new) else { return 0 }
        return to > from ? 1 : -1
    }
}

/// Two fingers across the sidebar move to the next or previous space, as in
/// Arc. Only trackpad swipes that are mostly sideways count, once per swipe,
/// so scrolling the list up and down is left alone.
struct SpaceSwipe: NSViewRepresentable {
    var canGo: (_ forward: Bool) -> Bool = { _ in true }
    /// Reports live horizontal travel while swiping, or `nil` on end/cancel.
    var progress: (_ travel: CGFloat?) -> Void = { _ in }
    let swiped: (_ forward: Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        coordinator.view = view
        coordinator.canGo = canGo
        coordinator.progress = progress
        coordinator.swiped = swiped
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak coordinator] event in
            coordinator?.handle(event)
            return event
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.canGo = canGo
        context.coordinator.progress = progress
        context.coordinator.swiped = swiped
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }

    final class Coordinator {
        weak var view: NSView?
        var canGo: (Bool) -> Bool = { _ in true }
        var progress: (CGFloat?) -> Void = { _ in }
        var swiped: (Bool) -> Void = { _ in }
        var monitor: Any?
        private var travel: CGFloat = 0
        private var done = false
        private var active = false

        func handle(_ event: NSEvent) {
            guard event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty,
                  let view, let window = view.window else { return }
            if let eventWindow = event.window, eventWindow !== window { return }
            let began = event.phase.contains(.began)
            let ended = event.phase.contains(.ended) || event.phase.contains(.cancelled)
            // Always release an active drift when the gesture ends, even if the cursor drifted outside bounds.
            if ended, active {
                if !done { progress(nil) }
                travel = 0
                done = false
                active = false
                return
            }
            // Fast-path reject vertical page scrolling before converting coordinates.
            if !began, !ended, travel == 0, abs(event.scrollingDeltaX) <= abs(event.scrollingDeltaY) * 1.5 {
                return
            }
            let inWindow = event.window === window ? event.locationInWindow
                : window.convertPoint(fromScreen: event.locationInWindow)
            guard view.bounds.contains(view.convert(inWindow, from: nil)) else { return }
            if began {
                travel = 0
                done = false
                active = false
            }
            if !done, abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) * 1.5 {
                travel += event.scrollingDeltaX
                active = true
                // Fingers moving left bring in the space to the right.
                let forward = travel < 0
                if SpaceSwipeMath.committed(travel: travel), canGo(forward) {
                    done = true
                    swiped(forward)
                } else {
                    progress(travel)
                }
            }
            if ended {
                if active, !done { progress(nil) }
                travel = 0
                done = false
                active = false
            }
        }
    }
}
