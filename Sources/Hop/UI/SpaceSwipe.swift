import AppKit
import SwiftUI

/// Two fingers across the sidebar move to the next or previous space, as in
/// Arc. Only trackpad swipes that are mostly sideways count, once per swipe,
/// so scrolling the list up and down is left alone.
struct SpaceSwipe: NSViewRepresentable {
    let swiped: (_ forward: Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        coordinator.view = view
        coordinator.swiped = swiped
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak coordinator] event in
            coordinator?.handle(event)
            return event
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { context.coordinator.swiped = swiped }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }

    final class Coordinator {
        weak var view: NSView?
        var swiped: (Bool) -> Void = { _ in }
        var monitor: Any?
        private var travel: CGFloat = 0
        private var done = false
        /// How far sideways a swipe goes before it counts.
        private let distance: CGFloat = 70

        func handle(_ event: NSEvent) {
            guard event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty,
                  let view, let window = view.window else { return }
            if let eventWindow = event.window, eventWindow !== window { return }
            let began = event.phase.contains(.began)
            let ended = event.phase.contains(.ended) || event.phase.contains(.cancelled)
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
            }
            if !done, abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) * 1.5 {
                travel += event.scrollingDeltaX
                if abs(travel) >= distance {
                    done = true
                    // Fingers moving left bring in the space to the right.
                    swiped(travel < 0)
                }
            }
            if ended {
                travel = 0
                done = false
            }
        }
    }
}
