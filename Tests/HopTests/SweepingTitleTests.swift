import Foundation
import Testing
@testable import Hop

@Suite("SweepingTitle Motion")
struct SweepingTitleTests {
    @Test func cruiseSpeedStaysCalmForShortAndLongTitles() {
        // Short overflow (60pt) and very long overflow (420pt) should both cruise around ~28 pt/s,
        // without an aggressive 4s cap accelerating long titles into a blur.
        let shortDur = SweepingMotion.sweepDuration(distance: 60)
        let longDur = SweepingMotion.sweepDuration(distance: 420)

        #expect(shortDur > 2.0 && shortDur < 3.0)
        #expect(longDur > 14.0 && longDur < 16.5)

        // Verify mid-sweep velocity on a long title matches SweepingMotion.speed (28 pt/s).
        let t0 = Date(timeIntervalSinceReferenceDate: 1000)
        let phase = SweepingMotion.Phase.sweeping(start: t0, from: 0, to: 420, duration: longDur)
        let a = phase.offset(at: t0.addingTimeInterval(5.0), maxOffset: 420)
        let b = phase.offset(at: t0.addingTimeInterval(6.0), maxOffset: 420)
        let velocity = b - a
        #expect(abs(velocity - SweepingMotion.speed) < 0.05)
    }

    @Test func interruptingSweepMidFlightNeverGoesNegativeOrSweepsBackwards() {
        let t0 = Date(timeIntervalSinceReferenceDate: 2000)
        let hoveredOverflow: CGFloat = 340
        let unhoveredOverflow: CGFloat = 312 // Simulates TabRow hiding its close button (+28pt room)
        let sweepDur = SweepingMotion.sweepDuration(distance: hoveredOverflow)
        let sweeping = SweepingMotion.Phase.sweeping(start: t0, from: 0, to: hoveredOverflow, duration: sweepDur)

        // Interrupt at t = 1.2s while mid-sweep.
        let interruptTime = t0.addingTimeInterval(1.2)
        let liveOffset = sweeping.offset(at: interruptTime, maxOffset: unhoveredOverflow)
        #expect(liveOffset > 20 && liveOffset < 40)

        let retDur = SweepingMotion.returnDuration(distance: liveOffset)
        let returning = SweepingMotion.Phase.returning(start: interruptTime, from: liveOffset, duration: retDur)

        // Sample across and past the entire return + original sweep duration.
        var previous = liveOffset
        for step in 0...60 {
            let dt = Double(step) * 0.05
            let val = returning.offset(at: interruptTime.addingTimeInterval(dt), maxOffset: unhoveredOverflow)
            #expect(val >= 0, "Offset must never go negative (which pushes text blank off the right edge)")
            #expect(val <= previous + 0.0001, "Return must be strictly monotonic back toward 0")
            previous = val
        }
        #expect(previous == 0)
    }

    @Test func heldSweepClampsCleanlyWhenRoomGrowsOnUnhover() {
        let t0 = Date(timeIntervalSinceReferenceDate: 3000)
        let held = SweepingMotion.Phase.held(offset: 300)
        // Room grows by 28pt when the close button hides, reducing overflow to 272pt.
        let clamped = held.offset(at: t0, maxOffset: 272)
        #expect(clamped == 272)

        let retDur = SweepingMotion.returnDuration(distance: clamped)
        let returning = SweepingMotion.Phase.returning(start: t0, from: clamped, duration: retDur)
        #expect(returning.offset(at: t0, maxOffset: 272) == 272)
        #expect(returning.offset(at: t0.addingTimeInterval(retDur), maxOffset: 272) == 0)
    }

    @Test func edgeFadesStayBoundedAndClearAtEndpoints() {
        // At rest with overflow: no leading fade, full trailing fade.
        let start = SweepingMotion.fades(offset: 0, overflow: 200, room: 160)
        #expect(start.leading == 0)
        #expect(start.trailing == SweepingMotion.edge)

        // Mid-sweep: both edges fade cleanly.
        let mid = SweepingMotion.fades(offset: 80, overflow: 200, room: 160)
        #expect(mid.leading == SweepingMotion.edge)
        #expect(mid.trailing == SweepingMotion.edge)

        // End of sweep: trailing fade clears completely so the last character is crisp.
        let end = SweepingMotion.fades(offset: 200, overflow: 200, room: 160)
        #expect(end.leading == SweepingMotion.edge)
        #expect(end.trailing == 0)

        // Narrow split segment: fades never exceed room width.
        let narrow = SweepingMotion.fades(offset: 50, overflow: 100, room: 20)
        #expect(narrow.leading + narrow.trailing <= 20)
    }
}
