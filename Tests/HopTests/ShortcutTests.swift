import AppKit
import Testing
@testable import Hop

/// Shortcuts as Settings › Shortcuts keeps, shows and checks them.
@MainActor @Suite struct ShortcutTests {
        private func key(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                             characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
        }

        @Test func textRoundTrips() {
            let cases: [(Shortcut, String, String)] = [
                (Shortcut("s", .command), "cmd+s", "⌘S"),
                (Shortcut("S", [.command, .shift]), "shift+cmd+s", "⇧⌘S"),
                (Shortcut("=", [.control, .shift]), "ctrl+shift+=", "⌃⇧="),
                (Shortcut("+", .command), "cmd++", "⌘+"),
                (Shortcut(Character(UnicodeScalar(NSLeftArrowFunctionKey)!), [.command, .option]), "opt+cmd+left", "⌥⌘←"),
                (Shortcut(Character(UnicodeScalar(NSF1FunctionKey + 4)!), []), "f5", "F5"),
                (Shortcut("\t", .control), "ctrl+tab", "⌃⇥"),
            ]
            for (shortcut, text, glyphs) in cases {
                #expect(shortcut.text == text)
                #expect(shortcut.glyphs == glyphs)
                #expect(Shortcut(text: text) == shortcut)
            }
            #expect(Shortcut(text: "") == nil)
            #expect(Shortcut(text: "cmd+") == nil)
            #expect(Shortcut(text: "cmd+nonsense") == nil)
        }

        @Test func keyPressesMakeShortcuts() throws {
            let cmdS = key(1, "s", .command)
            let baseS = try #require(cmdS.characters(byApplyingModifiers: .command)?.lowercased().first)
            #expect(Shortcut(event: cmdS) == Shortcut(baseS, .command))
            // ⇧ doesn't change which key it is: shifted ⌘⇧key keeps the unshifted base key
            // for the active keyboard layout ("]" on US QWERTY), as menus have it.
            let cmdShiftBracket = key(30, "}", [.command, .shift])
            let baseBracket = try #require(cmdShiftBracket.characters(byApplyingModifiers: .command)?.lowercased().first)
            #expect(Shortcut(event: cmdShiftBracket) == Shortcut(baseBracket, [.command, .shift]))
            #expect(Shortcut(event: key(123, String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!)), [.command, .function, .numericPad]))
                    == Shortcut(Character(UnicodeScalar(NSLeftArrowFunctionKey)!), .command))
            // ⌘Q is ⌘Q only: with ⌥ or ⇧ it's another shortcut.
            let cmdQ = key(12, "q", .command)
            let baseQ = try #require(cmdQ.characters(byApplyingModifiers: .command)?.lowercased().first)
            #expect(Shortcut(event: key(12, "q", [.command, .option])) != Shortcut(baseQ, .command))
            #expect(Shortcut(event: key(12, "q", [.command, .shift])) != Shortcut(baseQ, .command))
        }

        @Test func everyDefaultIsUsableAndDifferent() {
            var seen: [Shortcut: ShortcutAction] = [:]
            for action in ShortcutAction.allCases {
                guard let shortcut = action.defaultShortcut else { continue }
                #expect(ShortcutMap.problem(with: shortcut) == nil, "\(action) has a refused default \(shortcut.glyphs)")
                #expect(seen[shortcut] == nil, "\(action) and \(seen[shortcut].map { "\($0)" } ?? "") share \(shortcut.glyphs)")
                seen[shortcut] = action
            }
        }

        @Test func settingTakesFromTheCommandThatHadIt() {
            var map = ShortcutMap()
            #expect(map.shortcut(for: .toggleSidebar) == Shortcut("s", .command))

            // ⇧⌘C was Copy Link's.
            let taken = map.set(Shortcut("c", [.command, .shift]), for: .toggleSidebar)
            #expect(taken == .copyURL)
            #expect(map.shortcut(for: .toggleSidebar) == Shortcut("c", [.command, .shift]))
            #expect(map.shortcut(for: .copyURL) == nil)
            #expect(map.changes == ["toggleSidebar": "shift+cmd+c", "copyURL": ""])
            #expect(map.action(for: Shortcut("s", .command)) == nil)

            // Back to its default: ⌘S again, and Copy Link stays without one.
            #expect(map.set(Shortcut("s", .command), for: .toggleSidebar) == nil)
            #expect(map.changes == ["copyURL": ""])
            #expect(map.isChanged(.copyURL))
            #expect(!map.isChanged(.toggleSidebar))

            // A command with no default given one, then none again: nothing kept.
            map.set(Shortcut("t", [.command, .control]), for: .translate)
            #expect(map.changes["translate"] == "ctrl+cmd+t")
            map.set(nil, for: .translate)
            #expect(map.changes["translate"] == nil)

            // Taking from a command whose shortcut wasn't its default.
            map.set(Shortcut("e", [.command, .control]), for: .cast)
            map.set(Shortcut("e", [.command, .control]), for: .reader)
            #expect(map.shortcut(for: .cast) == nil)
            #expect(map.changes["cast"] == nil)
        }

        @Test func unreadableChangesAreDropped() {
            let map = ShortcutMap(changes: ["toggleSidebar": "ctrl+cmd+e", "gone": "cmd+k", "reload": "nonsense"])
            #expect(map.changes == ["toggleSidebar": "ctrl+cmd+e"])
            #expect(map.shortcut(for: .reload) == Shortcut("r", .command))
        }

        @Test func refusesFixedAndTypingKeys() {
            #expect(ShortcutMap.problem(with: Shortcut("q", .command)) == "⌘Q is Quit Hop")
            #expect(ShortcutMap.problem(with: Shortcut("q", [.command, .shift])) == "⇧⌘Q is Log Out")
            #expect(ShortcutMap.problem(with: Shortcut("c", .command)) == "⌘C is Copy")
            #expect(ShortcutMap.problem(with: Shortcut("3", .command)) == "⌘3 is Tab 3")
            #expect(ShortcutMap.problem(with: Shortcut("e", .option)) == "Use ⌘ or ⌃ with it")
            #expect(ShortcutMap.problem(with: Shortcut("e", .shift)) == "Use ⌘ or ⌃ with it")
            #expect(ShortcutMap.problem(with: Shortcut(Character(UnicodeScalar(NSF1FunctionKey + 5)!), [])) == nil)
            #expect(ShortcutMap.problem(with: Shortcut("e", [.command, .control])) == nil)
        }

        @Test func oldSettingsFilesStillRead() throws {
            let old = #"{"searchEngine":"google","pdfViewer":true}"#
            let settings = try JSONDecoder().decode(AppSettings.self, from: Data(old.utf8))
            #expect(settings.holdToQuit)
            #expect(settings.shortcuts.isEmpty)
            var changed = settings
            changed.shortcuts = ["toggleSidebar": "ctrl+cmd+e"]
            changed.holdToQuit = false
            let again = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(changed))
            #expect(again.shortcuts == ["toggleSidebar": "ctrl+cmd+e"])
            #expect(!again.holdToQuit)
        }
    }

extension AllTests {
    @MainActor @Suite struct ShortcutRecorderTests {
        /// Left on, it would take the first keys pressed on coming back to Hop.
        @Test func leavingHopStopsRecording() {
            let recorder = ShortcutRecorder.shared
            defer { recorder.stop() }
            var recorded = false
            recorder.toggle(.toggleSidebar) { _ in recorded = true }
            #expect(recorder.isRecording)
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
            #expect(!recorder.isRecording)
            #expect(!recorded)
        }
    }
}
