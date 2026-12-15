import SwiftUI

/// Pure time-based motion state for `SweepingTitle`. Driving offset from elapsed
/// time inside `TimelineView` instead of interrupting SwiftUI `withAnimation`
/// curves avoids additive-animation overshoot (which could push text past the
/// clipped frame and sweep backwards when unhovering mid-sweep).
enum SweepingMotion {
    /// How wide the fades are, at either end.
    static let edge: CGFloat = 14
    /// How long the pointer rests before the name moves.
    static let dwell: Duration = .milliseconds(450)
    /// Calm reading cruise speed, in points a second.
    static let speed: CGFloat = 28
    /// Smooth ease-in and ease-out ramp duration at each end of a sweep.
    static let ramp: TimeInterval = 0.30
    /// Safety upper bound only for extraordinarily long titles (~1,680pt+ overflow).
    static let maxSweepDuration: TimeInterval = 60

    enum Phase: Equatable {
        case idle
        case sweeping(start: Date, from: CGFloat, to: CGFloat, duration: TimeInterval)
        case held(offset: CGFloat)
        case returning(start: Date, from: CGFloat, duration: TimeInterval)

        var isAnimating: Bool {
            switch self {
            case .sweeping, .returning: true
            case .idle, .held: false
            }
        }

        func offset(at date: Date, maxOffset: CGFloat) -> CGFloat {
            let cap = max(0, maxOffset)
            guard cap > 0 else { return 0 }
            let raw: CGFloat
            switch self {
            case .idle:
                raw = 0
            case .sweeping(let start, let from, let to, let duration):
                let progress = SweepingMotion.sweepProgress(
                    elapsed: date.timeIntervalSince(start),
                    duration: duration
                )
                raw = from + (to - from) * progress
            case .held(let offset):
                raw = offset
            case .returning(let start, let from, let duration):
                let progress = SweepingMotion.returnProgress(
                    elapsed: date.timeIntervalSince(start),
                    duration: duration
                )
                raw = from * (1 - progress)
            }
            return min(max(raw, 0), cap)
        }
    }

    static func sweepDuration(distance: CGFloat) -> TimeInterval {
        guard distance > 0 else { return 0 }
        let raw = Double(distance / speed) + ramp
        return min(max(raw, ramp * 2), maxSweepDuration)
    }

    static func returnDuration(distance: CGFloat) -> TimeInterval {
        guard distance > 0 else { return 0 }
        return min(max(Double(distance / 420), 0.18), 0.40)
    }

    /// Trapezoidal velocity profile (quadratic ease-in, constant cruise, quadratic ease-out).
    static func sweepProgress(elapsed: TimeInterval, duration: TimeInterval) -> CGFloat {
        guard duration > 0 else { return 1 }
        let t = min(max(elapsed, 0), duration)
        let r = min(ramp, duration / 2)
        let denom = duration - r
        guard denom > 0 else { return t >= duration ? 1 : 0 }
        let h = 1 / denom
        if t < r {
            return CGFloat((h / (2 * r)) * t * t)
        } else if t <= duration - r {
            return CGFloat(h * (t - r / 2))
        } else {
            let u = duration - t
            return CGFloat(1 - (h / (2 * r)) * u * u)
        }
    }

    /// Cubic ease-out for gliding back to the start.
    static func returnProgress(elapsed: TimeInterval, duration: TimeInterval) -> CGFloat {
        guard duration > 0 else { return 1 }
        let t = min(max(elapsed / duration, 0), 1)
        let inv = 1 - t
        return CGFloat(1 - inv * inv * inv)
    }

    static func fades(offset: CGFloat, overflow: CGFloat, room: CGFloat) -> (leading: CGFloat, trailing: CGFloat) {
        let cap = min(edge, max(0, room * 0.4))
        let leading = min(cap, max(0, offset))
        let trailing = min(cap, max(0, overflow - offset))
        return (leading, trailing)
    }
}

/// A name on one line that fades out where it's cut rather than ending in
/// "…", and, held under the pointer a moment, slides along to show the rest,
/// gliding back when the pointer leaves. Under Reduce Motion it stays put and
/// the whole name is in its tooltip instead. Takes the width it's given.
struct SweepingTitle: View {
    let text: String
    var font: Font = .system(size: 13)
    /// The pointer is on the row it's in.
    let hovering: Bool

    @State private var full: CGFloat = 0
    @State private var room: CGFloat = 0
    @State private var phase: SweepingMotion.Phase = .idle

    private struct Trigger: Equatable {
        let hovering: Bool
        let text: String
    }

    var body: some View {
        let overflow = max(0, full - room)
        let cut = overflow > 0.5
        let reduced = Motion.reduced

        Text(" ")
            .font(font)
            .lineLimit(1)
            .hidden()
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { room = $0 }
            .overlay(alignment: .leading) {
                TimelineView(.animation(paused: !phase.isAnimating || reduced)) { context in
                    let currentOffset = reduced ? 0 : phase.offset(at: context.date, maxOffset: overflow)
                    let fades = SweepingMotion.fades(offset: currentOffset, overflow: overflow, room: room)
                    Text(text)
                        .font(font)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { full = $0 }
                        .offset(x: -currentOffset)
                        .animation(nil, value: currentOffset)
                        .allowsHitTesting(false)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                        .clipped()
                        .mask {
                            HStack(spacing: 0) {
                                if fades.leading > 0.01 {
                                    LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                                        .frame(width: fades.leading)
                                }
                                Rectangle()
                                if fades.trailing > 0.01 {
                                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                                        .frame(width: fades.trailing)
                                }
                            }
                        }
                }
            }
            .help(cut && reduced ? text : "")
            .task(id: Trigger(hovering: hovering, text: text)) {
                await runPhase()
            }
            .onChange(of: text) {
                phase = .idle
            }
            .onChange(of: room) {
                reconcileRoomChange()
            }
            .onChange(of: reduced) {
                if reduced { phase = .idle }
            }
            .onDisappear {
                phase = .idle
            }
    }

    private func runPhase() async {
        let overflow = max(0, full - room)
        if !hovering || Motion.reduced {
            let now = Date()
            let current = phase.offset(at: now, maxOffset: overflow)
            guard !Motion.reduced, current > 0.5 else {
                phase = .idle
                return
            }
            let duration = SweepingMotion.returnDuration(distance: current)
            let returning = SweepingMotion.Phase.returning(start: now, from: current, duration: duration)
            phase = returning
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled, phase == returning else { return }
            phase = .idle
            return
        }

        // If re-hovered while gliding back, let the short return finish cleanly during dwell.
        if case .returning(let start, _, let duration) = phase {
            let remaining = start.addingTimeInterval(duration).timeIntervalSinceNow
            let dwellSeconds = Double(SweepingMotion.dwell.components.seconds)
                + Double(SweepingMotion.dwell.components.attoseconds) / 1e18
            if remaining > 0, remaining < dwellSeconds {
                try? await Task.sleep(for: .seconds(remaining))
                guard !Task.isCancelled else { return }
                phase = .idle
                try? await Task.sleep(for: .seconds(dwellSeconds - remaining))
            } else {
                try? await Task.sleep(for: SweepingMotion.dwell)
            }
        } else {
            try? await Task.sleep(for: SweepingMotion.dwell)
        }
        guard !Task.isCancelled, !Motion.reduced else { return }

        let target = max(0, full - room)
        guard target > 0.5 else {
            phase = .idle
            return
        }
        let now = Date()
        let startOffset = min(phase.offset(at: now, maxOffset: target), target)
        let remaining = target - startOffset
        guard remaining > 0.5 else {
            phase = .held(offset: target)
            return
        }
        let duration = SweepingMotion.sweepDuration(distance: remaining)
        let sweeping = SweepingMotion.Phase.sweeping(
            start: now,
            from: startOffset,
            to: target,
            duration: duration
        )
        phase = sweeping
        try? await Task.sleep(for: .seconds(duration))
        guard !Task.isCancelled, phase == sweeping else { return }
        let finalOffset = min(target, max(0, full - room))
        phase = finalOffset > 0.5 ? .held(offset: finalOffset) : .idle
    }

    private func reconcileRoomChange() {
        let overflow = max(0, full - room)
        if overflow <= 0.5 {
            phase = .idle
        } else if case .held(let heldOffset) = phase, heldOffset > overflow {
            phase = .held(offset: overflow)
        }
    }
}
