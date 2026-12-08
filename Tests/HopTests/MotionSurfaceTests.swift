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
    }
}
