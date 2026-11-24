import SwiftUI

extension FocusedValues {
    /// The browser of the window in front: the main one or a private one.
    @Entry var browser: Browser?
}

struct HopCommands: Commands {
    let main: Browser
    @FocusedValue(\.browser) private var focused: Browser?
    @Environment(\.openWindow) private var openWindow

    /// Menu commands act on the window in front.
    private var browser: Browser { focused ?? main }

    /// ⌘W: in a browser's window, its page in front; any other window
    /// (Settings) just closes, instead of taking a tab from the main one.
    private func closeTabOrWindow() {
        guard let key = NSApp.keyWindow else { return browser.closeSelected() }
        // A sheet over the window (Library, Move Over): not the tab behind it.
        if key.sheetParent != nil { return }
        if focused != nil || key === main.window || main.activeLittleID != nil { return browser.closeSelected() }
        key.performClose(nil)
    }

    var body: some Commands {
        CommandGroup(after: .appInfo) { UpdatesMenuItem() }
        CommandGroup(replacing: .newItem) {
            Button("New Tab") { browser.showCommandBar(.newTab) }
                .keyboardShortcut("t")
            Button("New Window") { (browser.isPrivate ? main : browser).openNewWindow() }
                .keyboardShortcut("n")
            Button("New Private Window") { openWindow(id: "private") }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Button("Open Location…") { browser.showCommandBar(.editCurrent) }
                .keyboardShortcut("l")
            Button("New Folder") { browser.newFolder() }
                .keyboardShortcut("n", modifiers: [.command, .option])
            Button("New Space…") { browser.creatingSpace = true }
                .keyboardShortcut("n", modifiers: [.command, .control])
                .disabled(browser.isPrivate)
            Button("Move Over from Dia or Arc…") { main.importing = true }
                .disabled(browser.isPrivate)
            Divider()
            Button("Close Tab") { closeTabOrWindow() }
                .keyboardShortcut("w")
            Button("Reopen Closed Tab") { browser.reopenClosed() }
                .keyboardShortcut("t", modifiers: [.command, .shift])
        }

        // Save Page As goes with Print: the File menu's save slot exists only
        // in apps with documents. Neither shortcut is reserved, so a page with
        // its own saving or printing (a document editor) answers it first.
        CommandGroup(replacing: .printItem) {
            Button("Save Page As…") { browser.savePage() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(browser.pageTab?.webView == nil)
            Button("Print…") { browser.printPage() }
                .keyboardShortcut("p")
                .disabled(browser.frontWebView == nil || (browser.reader == nil && browser.source == nil && browser.pageTab?.pdfViewer?.canPrint == false))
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
            Button(browser.sidebarVisible ? "Hide Sidebar" : "Show Sidebar") { browser.toggleSidebar() }
                .keyboardShortcut("s")
            Divider()
            Button("Reload Page") { browser.reload() }
                .keyboardShortcut("r")
            Button(browser.reader == nil ? "Show Reader" : "Hide Reader") { browser.toggleReader() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button(browser.translationTitle) { browser.toggleTranslation() }
                .disabled(browser.pageTab?.webView == nil || browser.pageTab?.pdfName != nil)
            Button("Float Video") { browser.toggleFloatingVideo() }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            Button("Cast…") { browser.cast() }
                .disabled(browser.pageTab?.webView == nil)
            Button("Actual Size") { browser.zoom(to: 1) }
                .keyboardShortcut("0")
            Button("Zoom In") { browser.zoom(by: 0.1) }
                .keyboardShortcut("=")
            Button("Zoom Out") { browser.zoom(by: -0.1) }
                .keyboardShortcut("-")
        }

        CommandMenu("Develop") {
            Button("Show Web Inspector") { browser.toggleInspector() }
                .keyboardShortcut("i", modifiers: [.command, .option])
            Button("Show JavaScript Console") { browser.showConsole() }
                .keyboardShortcut("j", modifiers: [.command, .option])
            Button("Inspect Element") { browser.inspectElement() }
                .keyboardShortcut("c", modifiers: [.command, .option])
            Button(browser.source == nil ? "View Page Source" : "Hide Page Source") { browser.toggleSource() }
                .keyboardShortcut("u", modifiers: [.command, .option])
                .disabled(browser.source == nil && (browser.pageTab?.webView == nil || browser.pageTab?.pdfName != nil))
            Divider()
            Button("Reload Ignoring Cache") { browser.reloadFromOrigin() }
                .keyboardShortcut("r", modifiers: [.command, .option])
        }

        CommandMenu("History") {
            Button("Show Library") { browser.showingLibrary = true }
                .keyboardShortcut("y")
            Divider()
            Button("Back") { browser.goBack() }
                .keyboardShortcut("[")
            Button("Forward") { browser.goForward() }
                .keyboardShortcut("]")
        }

        CommandMenu("Tabs") {
            Button("Pin or Unpin Tab") { browser.togglePinSelected() }
                .keyboardShortcut("d")
            Menu("Move to Space") {
                ForEach(browser.spaces.filter { $0.id != browser.currentSpaceID }) { space in
                    Button {
                        if let split = browser.visibleSplit {
                            browser.moveToSpace(.split(split.id), to: space)
                        } else if let tab = browser.selectedTab {
                            browser.moveToSpace(.tab(tab.id), to: space)
                        }
                    } label: {
                        Label { Text(space.name) } icon: { Image(nsImage: space.tint.menuDotImage) }
                    }
                }
            }
            .disabled(browser.isPrivate || browser.activeLittleID != nil || browser.spaces.count < 2 || browser.selectedTab == nil)
            Button("Next Tab") { browser.selectAdjacent(1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Previous Tab") { browser.selectAdjacent(-1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
            Divider()
            Menu("Split View") {
                Button("Open in Split View…") { browser.showCommandBar(.split()) }
                    .keyboardShortcut("=", modifiers: [.control, .shift])
                    .disabled(browser.selectedTab == nil || browser.activeLittleID != nil)
                Button("Separate Tabs") { browser.separateSplit() }
                    .keyboardShortcut("-", modifiers: [.control, .shift])
                    .disabled(browser.visibleSplit == nil)
                Button("Swap Panes") { browser.swapPanes() }
                    .keyboardShortcut("\\", modifiers: [.control, .shift])
                    .disabled(browser.visibleSplit == nil)
                Divider()
                Button("Focus Previous Pane") { browser.focusAdjacentPane(-1) }
                    .keyboardShortcut("[", modifiers: [.control, .shift])
                    .disabled(browser.visibleSplit == nil)
                Button("Focus Next Pane") { browser.focusAdjacentPane(1) }
                    .keyboardShortcut("]", modifiers: [.control, .shift])
                    .disabled(browser.visibleSplit == nil)
                ForEach(1...SplitRecord.maxPanes, id: \.self) { n in
                    Button("Focus Pane \(n)") { browser.focusPane(number: n) }
                        .keyboardShortcut(KeyEquivalent(Character(String(n))), modifiers: [.control, .shift])
                        .disabled((browser.visibleSplit?.tabs.count ?? 0) < n)
                }
                Divider()
                Button("Equalize Panes") { browser.equalizeSplit() }
                    .disabled(browser.visibleSplit == nil)
            }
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

/// Hop › Check for Updates…, or, once an update is waiting, a way to have it now.
struct UpdatesMenuItem: View {
    private let updates = Updates.shared

    var body: some View {
        if updates.isOn {
            if let waiting = updates.waiting {
                Button("Restart to Update to Hop \(waiting)…") { updates.restartToUpdate() }
            } else {
                Button("Check for Updates…") { updates.check() }
                    .disabled(!updates.canCheck)
            }
        }
    }
}
