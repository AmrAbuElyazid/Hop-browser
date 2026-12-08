import AppKit
import SwiftUI
import Testing
@testable import Hop

extension AllTests {
    @MainActor @Suite(.serialized) struct MotionTests {
        private func reset() {
            Motion.testReduceMotion = nil
            Motion.testLowPower = nil
        }

        @Test func reduceMotionDisablesAllOptionalAnimationsAndScaleGive() {
            defer { reset() }
            Motion.testReduceMotion = true
            Motion.testLowPower = false

            #expect(Motion.reduced)
            #expect(Motion.glide == nil)
            #expect(Motion.settle == nil)
            #expect(Motion.snap == nil)
            #expect(Motion.pop == nil)
            #expect(Motion.quick == nil)
            #expect(Motion.giveScale(pressed: true, depth: Motion.Give.row) == 1)
            #expect(Motion.giveScale(pressed: true, depth: Motion.Give.tile) == 1)
            #expect(Motion.giveScale(pressed: true, depth: Motion.Give.icon) == 1)
            #expect(Motion.giveScale(pressed: true, depth: Motion.Give.dot) == 1)
        }

        @Test func lowPowerSimplifiesSpringsToEaseOut() {
            defer { reset() }
            Motion.testReduceMotion = false
            Motion.testLowPower = true

            #expect(!Motion.reduced)
            #expect(Motion.light)
            #expect(Motion.glide == .easeOut(duration: 0.16))
            #expect(Motion.settle == .easeOut(duration: 0.16))
            #expect(Motion.snap == .easeOut(duration: 0.12))
            #expect(Motion.pop == .easeOut(duration: 0.16))
            #expect(Motion.quick == .easeOut(duration: 0.12))
        }

        @Test func giveScaleAppliesOnlyWhenPressedAndNotReduced() {
            defer { reset() }
            Motion.testReduceMotion = false
            Motion.testLowPower = false

            #expect(Motion.giveScale(pressed: false, depth: Motion.Give.row) == 1)
            #expect(Motion.giveScale(pressed: true, depth: Motion.Give.row) == Motion.Give.row)
            #expect(Motion.giveScale(pressed: false, depth: Motion.Give.dot) == 1)
            #expect(Motion.giveScale(pressed: true, depth: Motion.Give.dot) == Motion.Give.dot)
        }

        @Test func downloadPulseDurationsAreAlwaysPositiveAndRespectReduceMotion() {
            for reduced in [false, true] {
                for light in [false, true] {
                    let k = DownloadPulse.keyframes(reduced: reduced, light: light)
                    #expect(k.up > 0)
                    #expect(k.down > 0)
                    #expect(k.peak == (reduced ? 1 : 1.3))
                    let expectedSpan = light ? 0.16 : 0.3
                    #expect(abs((k.up + k.down) - expectedSpan) < 0.0001)
                }
            }
        }

        @Test func downloadsGlyphFractionAveragesRunningItemsOnly() {
            #expect(DownloadsGlyph.fraction(of: []) == nil)

            let finished = DownloadItem(filename: "done.zip")
            finished.state = .finished
            finished.fraction = 1.0
            let failed = DownloadItem(filename: "bad.zip")
            failed.state = .failed
            failed.fraction = 0.2
            #expect(DownloadsGlyph.fraction(of: [finished, failed]) == nil)

            let run1 = DownloadItem(filename: "a.dmg")
            run1.state = .running
            run1.fraction = 0.25
            let run2 = DownloadItem(filename: "b.dmg")
            run2.state = .running
            run2.fraction = 0.75
            let avg = DownloadsGlyph.fraction(of: [finished, run1, failed, run2])
            #expect(avg != nil)
            if let avg { #expect(abs(avg - 0.5) < 0.0001) }
        }

        @Test func spaceSwipeMathResistanceCommitAndDirection() {
            // Bounded, odd-symmetric, monotonic, and damped by 0.35 at edges.
            #expect(SpaceSwipeMath.drift(travel: 0, canGo: true) == 0)
            let d30 = SpaceSwipeMath.drift(travel: 30, canGo: true)
            let d60 = SpaceSwipeMath.drift(travel: 60, canGo: true)
            let d500 = SpaceSwipeMath.drift(travel: 500, canGo: true)
            #expect(d30 > 0 && d60 > d30 && d500 > d60 && d500 < 24)
            #expect(abs(SpaceSwipeMath.drift(travel: -60, canGo: true) + d60) < 0.0001)
            let edge60 = SpaceSwipeMath.drift(travel: 60, canGo: false)
            #expect(abs(edge60 - d60 * 0.35) < 0.0001)

            // Commit threshold is exactly 70pt in either direction.
            #expect(!SpaceSwipeMath.committed(travel: 69.9))
            #expect(!SpaceSwipeMath.committed(travel: -69.9))
            #expect(SpaceSwipeMath.committed(travel: 70))
            #expect(SpaceSwipeMath.committed(travel: -70))

            // Direction across space order, edges, and deleted/missing IDs.
            let s1 = UUID(), s2 = UUID(), s3 = UUID(), missing = UUID()
            let ids = [s1, s2, s3]
            #expect(SpaceSwipeMath.direction(from: s1, to: s2, in: ids) == 1)
            #expect(SpaceSwipeMath.direction(from: s3, to: s1, in: ids) == -1)
            #expect(SpaceSwipeMath.direction(from: s2, to: s2, in: ids) == 0)
            #expect(SpaceSwipeMath.direction(from: missing, to: s1, in: ids) == 0)
            #expect(SpaceSwipeMath.direction(from: s1, to: missing, in: ids) == 0)
        }
    }
}
