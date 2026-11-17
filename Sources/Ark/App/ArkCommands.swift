import SwiftUI

struct ArkCommands: Commands {
    let browser: Browser

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Tab") { browser.showCommandBar(.newTab) }
                .keyboardShortcut("t")
            Button("Open Location…") { browser.showCommandBar(.editCurrent) }
                .keyboardShortcut("l")
            Button("New Folder") { browser.newFolder() }
                .keyboardShortcut("n", modifiers: [.command, .option])
            Button("New Space…") { browser.creatingSpace = true }
                .keyboardShortcut("n", modifiers: [.command, .control])
            Divider()
            Button("Close Tab") { browser.closeSelected() }
                .keyboardShortcut("w")
            Button("Reopen Closed Tab") { browser.reopenClosed() }
                .keyboardShortcut("t", modifiers: [.command, .shift])
        }

        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Copy URL") { browser.copySelectedURL() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
        }

        CommandGroup(after: .textEditing) {
            Divider()
            Button("Find…") { browser.showFind() }
                .keyboardShortcut("f")
            Button("Find Next") { browser.find(backwards: false) }
                .keyboardShortcut("g")
            Button("Find Previous") { browser.find(backwards: true) }
                .keyboardShortcut("g", modifiers: [.command, .shift])
        }

        CommandGroup(replacing: .sidebar) {
            Button("Toggle Sidebar") { browser.toggleSidebar() }
                .keyboardShortcut("s")
            Divider()
            Button("Reload Page") { browser.reload() }
                .keyboardShortcut("r")
            Button("Actual Size") { browser.zoom(to: 1) }
                .keyboardShortcut("0")
            Button("Zoom In") { browser.zoom(by: 0.1) }
                .keyboardShortcut("=")
            Button("Zoom Out") { browser.zoom(by: -0.1) }
                .keyboardShortcut("-")
        }

        CommandMenu("History") {
            Button("Back") { browser.goBack() }
                .keyboardShortcut("[")
            Button("Forward") { browser.goForward() }
                .keyboardShortcut("]")
        }

        CommandMenu("Tabs") {
            Button("Pin or Unpin Tab") { browser.togglePinSelected() }
                .keyboardShortcut("d")
            Button("Next Tab") { browser.selectAdjacent(1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Previous Tab") { browser.selectAdjacent(-1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
            Divider()
            ForEach(1...9, id: \.self) { n in
                Button(n == 9 ? "Last Tab" : "Tab \(n)") { browser.selectTab(number: n) }
                    .keyboardShortcut(KeyEquivalent(Character(String(n))))
            }
            Divider()
            Button("Archive Today’s Tabs") { browser.clearToday() }
        }

        CommandMenu("Spaces") {
            ForEach(1...9, id: \.self) { n in
                Button("Space \(n)") { browser.switchToSpace(number: n) }
                    .keyboardShortcut(KeyEquivalent(Character(String(n))), modifiers: .control)
            }
            Divider()
            Button("Edit Current Space…") { browser.editingSpaceID = browser.currentSpaceID }
        }
    }
}
