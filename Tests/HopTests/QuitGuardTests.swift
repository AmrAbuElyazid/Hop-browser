import AppKit
import Testing
@testable import Hop

extension AllTests {
    /// Hold-or-press-twice ⌘Q state machine without showing the HUD or terminating the test runner.
    @MainActor @Suite(.serialized) struct QuitGuardTests {
        private func cmdQKeyCode() -> UInt16 {
            for code in UInt16(0)..<128 {
                if let e = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: .command,
                    timestamp: 0, windowNumber: 0, context: nil,
                    characters: "q", charactersIgnoringModifiers: "q", isARepeat: false, keyCode: code
                ), Shortcut(event: e) == Shortcut("q", .command) {
                    return code
                }
            }
            return 12
        }

        private func keyEvent(_ type: NSEvent.EventType, code: UInt16, chars: String = "q",
                              flags: NSEvent.ModifierFlags = .command, repeatFlag: Bool = false) -> NSEvent {
            NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: 0, context: nil,
                characters: chars, charactersIgnoringModifiers: chars, isARepeat: repeatFlag, keyCode: code
            )!
        }

        @Test func doublePressAndFlagsReleaseTriggerQuitAndBypassWhenDisabled() {
            let savedOn = QuitGuard.isOn
            let savedQuit = QuitGuard.quit
            let savedSuppress = QuitGuard.suppressHUDForTests
            var quitCount = 0
            QuitGuard.suppressHUDForTests = true
            QuitGuard.quit = { quitCount += 1 }
            QuitGuard.resetForTests()
            defer {
                QuitGuard.resetForTests()
                QuitGuard.isOn = savedOn
                QuitGuard.quit = savedQuit
                QuitGuard.suppressHUDForTests = savedSuppress
                ShortcutRecorder.shared.stop()
            }

            let qCode = cmdQKeyCode()

            // Disabled: event is ignored and passes through.
            QuitGuard.isOn = false
            #expect(QuitGuard.takeForTests(keyEvent(.keyDown, code: qCode)) == false)
            #expect(QuitGuard.debugPhase == "none")

            // Recording shortcuts: also bypassed.
            QuitGuard.isOn = true
            ShortcutRecorder.shared.toggle(.toggleSidebar) { _ in }
            #expect(QuitGuard.takeForTests(keyEvent(.keyDown, code: qCode)) == false)
            ShortcutRecorder.shared.stop()

            // Non-⌘Q shortcut (⌘⇧Q) passes through.
            #expect(QuitGuard.takeForTests(keyEvent(.keyDown, code: qCode, flags: [.command, .shift])) == false)

            // First ⌘Q press enters `.holding`; repeats are swallowed without quitting.
            #expect(QuitGuard.takeForTests(keyEvent(.keyDown, code: qCode)) == true)
            #expect(QuitGuard.debugPhase == "holding")
            #expect(QuitGuard.takeForTests(keyEvent(.keyDown, code: qCode, repeatFlag: true)) == true)
            #expect(quitCount == 0)

            // Releasing Q transitions to `.released`.
            #expect(QuitGuard.takeForTests(keyEvent(.keyUp, code: qCode)) == false)
            #expect(QuitGuard.debugPhase == "released")
            #expect(quitCount == 0)

            // Second ⌘Q press while `.released` quits and resets to `.idle`.
            #expect(QuitGuard.takeForTests(keyEvent(.keyDown, code: qCode)) == true)
            #expect(quitCount == 1)
            #expect(QuitGuard.debugPhase == "none")

            // Releasing Command (flagsChanged without .command) also transitions `.holding` -> `.released`.
            #expect(QuitGuard.takeForTests(keyEvent(.keyDown, code: qCode)) == true)
            #expect(QuitGuard.debugPhase == "holding")
            let flagsUp = NSEvent.keyEvent(
                with: .flagsChanged, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 55
            )!
            #expect(QuitGuard.takeForTests(flagsUp) == false)
            #expect(QuitGuard.debugPhase == "released")
        }
    }
}
