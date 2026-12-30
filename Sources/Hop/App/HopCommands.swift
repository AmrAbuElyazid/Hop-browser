import SwiftUI

extension FocusedValues {
    /// The browser of the window in front: the main one or a private one.
    @Entry var browser: Browser?
    /// Settings, when it's in front: Find goes to its search field, not the page behind it.
    @Entry var settingsNavigation: SettingsNavigation?
}

struct HopCommands: Commands {
    let main: Browser
    @FocusedValue(\.browser) private var focused: Browser?
    @FocusedValue(\.settingsNavigation) private var settingsNavigation
    @Environment(\.openWindow) private var openWindow

    /// Menu commands act on the window in front.
    private var browser: Browser { focused ?? main }

    /// ⌘W: in a browser's window, its page in front; any other window
    /// (Settings) just closes, instead of taking a tab from the main one.
    private func closeTabOrWindow() {
        guard let key = NSApp.keyWindow else { return browser.closeSelected() }
        // A sheet over the window (Library, Move Over): not the tab behind it.
        // A page's own dialog goes with its tab, so a page can't keep itself
        // open with one after another; "Leave this page?" waits for its answer.
        if key.sheetParent != nil { return Browser.closeTab(showing: key) }
        if let owner = FullScreenControl.owning(window: key),
           let tab = owner.fullscreenTab,
           let page = owner.fullscreenPage {
            FullScreenControl.exitFullscreen(in: page) {
                owner.browser.closeFullscreenTab(tab)
            }
            return
        }
        if focused != nil || key === main.window || main.activeLittleID != nil { return browser.closeSelected() }
        key.performClose(nil)
    }

    /// Find goes to Settings' search when Settings is in front, and to the
    /// Library's over the Library. Over any other sheet it does nothing, as ⌘W
    /// does: the page it would search is out of sight behind it.
    private func find() {
        if let settingsNavigation { return settingsNavigation.find() }
        guard let parent = NSApp.keyWindow?.sheetParent else { return browser.showFind() }
        if browser.showingLibrary, parent === browser.window { browser.findInLibrary() }
    }

    private var sheetInFront: Bool { NSApp.keyWindow?.sheetParent != nil }

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            UpdatesMenuItem()
            Button("Install Command Line Tool…") { HopCLIInstaller.installInteractive() }
        }
        CommandGroup(replacing: .newItem) {
            Button("New Tab") { browser.showCommandBar(.newTab) }
                .shortcut(.newTab)
            Button("New Window") { (browser.isPrivate ? main : browser).openNewWindow() }
                .shortcut(.newWindow)
            Button("New Private Window") { openWindow(id: "private") }
                .shortcut(.newPrivateWindow)
            Button("Open Location…") { browser.showCommandBar(.editCurrent) }
                .shortcut(.openLocation)
            Button("New Folder") { browser.newFolder() }
                .shortcut(.newFolder)
            Button("New Space…") { browser.creatingSpace = true }
                .shortcut(.newSpace)
                .disabled(browser.isPrivate)
            Button("Move Over from Dia or Arc…") { browser.importing = true }
                .disabled(browser.isPrivate)
            Divider()
            Button("Close Tab") { closeTabOrWindow() }
                .shortcut(.closeTab)
            Button("Reopen Closed Tab") { browser.reopenClosed() }
                .shortcut(.reopenClosedTab)
        }

        // Save Page As goes with Print: the File menu's save slot exists only
        // in apps with documents. Neither shortcut is reserved, so a page with
        // its own saving or printing (a document editor) answers it first.
        CommandGroup(replacing: .printItem) {
            Button("Save Page As…") { browser.savePage() }
                .shortcut(.savePage)
                .disabled(browser.pageTab?.webView == nil)
            Button("Print…") { browser.printPage() }
                .shortcut(.print)
                .disabled(browser.frontWebView == nil || (browser.reader == nil && browser.source == nil && browser.pageTab?.pdfViewer?.canPrint == false))
        }

        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Copy URL") { browser.copySelectedURL() }
                .shortcut(.copyURL)
        }

        CommandGroup(after: .textEditing) {
            Divider()
            Button("Find…") { find() }
                .shortcut(.find)
            Button("Find Next") { if !sheetInFront { browser.find(backwards: false) } }
                .shortcut(.findNext)
            Button("Find Previous") { if !sheetInFront { browser.find(backwards: true) } }
                .shortcut(.findPrevious)
        }

        CommandGroup(replacing: .sidebar) {
            Button(browser.sidebarVisible ? "Hide Sidebar" : "Show Sidebar") { browser.toggleSidebar() }
                .shortcut(.toggleSidebar)
            Divider()
            Button("Reload Page") { browser.reload() }
                .shortcut(.reload)
            Button(browser.reader == nil ? "Show Reader" : "Hide Reader") { browser.toggleReader() }
                .shortcut(.reader)
            Button(browser.translationTitle) { browser.toggleTranslation() }
                .shortcut(.translate)
                .disabled(browser.pageTab?.webView == nil || browser.pageTab?.pdfName != nil)
            Button("Float Video") { browser.toggleFloatingVideo() }
                .shortcut(.floatVideo)
            Button("Cast…") { browser.cast() }
                .shortcut(.cast)
                .disabled(browser.pageTab?.webView == nil)
            Button("Actual Size") { browser.zoom(to: nil) }
                .shortcut(.actualSize)
            Button("Zoom In") { browser.zoom(by: 0.1) }
                .shortcut(.zoomIn)
            Button("Zoom Out") { browser.zoom(by: -0.1) }
                .shortcut(.zoomOut)
        }

        CommandMenu("Develop") {
            Button("Show Web Inspector") { browser.toggleInspector() }
                .shortcut(.webInspector)
            Button("Show JavaScript Console") { browser.showConsole() }
                .shortcut(.javaScriptConsole)
            Button("Inspect Element") { browser.inspectElement() }
                .shortcut(.inspectElement)
            Button(browser.source == nil ? "View Page Source" : "Hide Page Source") { browser.toggleSource() }
                .shortcut(.viewSource)
                .disabled(browser.source == nil && (browser.pageTab?.webView == nil || browser.pageTab?.pdfName != nil))
            Divider()
            Button("Reload Ignoring Cache") { browser.reloadFromOrigin() }
                .shortcut(.reloadIgnoringCache)
        }

        CommandMenu("History") {
            Button("Show Library") { browser.showingLibrary = true }
                .shortcut(.library)
            Divider()
            Button("Back") { browser.goBack() }
                .shortcut(.back)
            Button("Forward") { browser.goForward() }
                .shortcut(.forward)
        }

        CommandMenu("Tabs") {
            Button("Pin or Unpin Tab") { browser.togglePinSelected() }
                .shortcut(.pinTab)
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
                .shortcut(.nextTab)
            Button("Previous Tab") { browser.selectAdjacent(-1) }
                .shortcut(.previousTab)
            Divider()
            Menu("Split View") {
                Button("Open in Split View…") { browser.showCommandBar(.split()) }
                    .shortcut(.openSplit)
                    .disabled(browser.selectedTab == nil || browser.activeLittleID != nil)
                // The pane you're in comes out (a split of two ends).
                Button("Separate Tabs") { browser.separateFocusedPane() }
                    .shortcut(.separateSplit)
                    .disabled(browser.visibleSplit == nil)
                Button("Swap Panes") { browser.swapPanes() }
                    .shortcut(.swapPanes)
                    .disabled(browser.visibleSplit == nil)
                Divider()
                Button("Focus Previous Pane") { browser.focusAdjacentPane(-1) }
                    .shortcut(.focusPreviousPane)
                    .disabled(browser.visibleSplit == nil)
                Button("Focus Next Pane") { browser.focusAdjacentPane(1) }
                    .shortcut(.focusNextPane)
                    .disabled(browser.visibleSplit == nil)
                ForEach(1...SplitRecord.maxPanes, id: \.self) { n in
                    Button("Focus Pane \(n)") { browser.focusPane(number: n) }
                        .keyboardShortcut(KeyEquivalent(Character(String(n))), modifiers: [.control, .shift])
                        .disabled((browser.visibleSplit?.tabs.count ?? 0) < n)
                }
                Divider()
                Button("Equalize Panes") { browser.equalizeSplit() }
                    .shortcut(.equalizePanes)
                    .disabled(browser.visibleSplit == nil)
            }
            Divider()
            ForEach(1...9, id: \.self) { n in
                Button(n == 9 ? "Last Tab" : "Tab \(n)") { browser.selectTab(number: n) }
                    .keyboardShortcut(KeyEquivalent(Character(String(n))))
            }
            Divider()
            Button("Archive Today’s Tabs") { browser.confirmClearToday() }
                .shortcut(.archiveToday)
        }

        CommandMenu("Spaces") {
            ForEach(1...9, id: \.self) { n in
                Button("Space \(n)") { browser.switchToSpace(number: n) }
                    .keyboardShortcut(KeyEquivalent(Character(String(n))), modifiers: .control)
            }
            Divider()
            Button("Edit Current Space…") { browser.editingSpaceID = browser.currentSpaceID }
                .shortcut(.editSpace)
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
