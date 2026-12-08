import AppKit
import WebKit

/// Browser shortcuts Hop answers before the page does.
///
/// WebKit hands every shortcut to the page first and only passes it on to
/// Hop's menus after the page's process replies. For ⌘T that round trip
/// meant keys typed straight after it reached the page before the command
/// bar existed. As in Chrome, the shortcuts that run the browser itself
/// aren't the page's to take; ones pages legitimately use (⌘F in a document
/// editor, zoom in a design tool) still go to the page first.
enum ReservedShortcuts {
    private static var monitor: Any?

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let handled = MainActor.assumeIsolated {
                handle(event)
            }
            return handled ? nil : event
        }
    }

    private static func handle(_ event: NSEvent) -> Bool {
        guard isReserved(event), pageHasKeyboard(event.window) else { return false }
        // Inside WebKit's HTML5 fullscreen window, route directly to the owning
        // Browser and exit fullscreen cleanly before switching/opening/closing tabs.
        if let owner = FullScreenControl.owning(window: event.window),
           let fullscreenPage = owner.fullscreenPage {
            return performInFullscreen(event, browser: owner.browser, page: fullscreenPage)
        }
        return NSApp.mainMenu?.performKeyEquivalent(with: event) == true
    }

    private static func performInFullscreen(_ event: NSEvent, browser: Browser, page: WKWebView) -> Bool {
        guard let shortcut = Shortcut(event: event) else { return false }
        if let action = Shortcuts.shared.map.action(for: shortcut), action.isReserved {
            switch action {
            case .back:
                page.goBack()
                return true
            case .forward:
                page.goForward()
                return true
            case .newTab:
                FullScreenControl.exitFullscreen(in: page)
                browser.window?.makeKeyAndOrderFront(nil)
                browser.showCommandBar(.newTab)
                return true
            case .openLocation:
                FullScreenControl.exitFullscreen(in: page)
                browser.window?.makeKeyAndOrderFront(nil)
                browser.showCommandBar(.editCurrent)
                return true
            case .closeTab:
                FullScreenControl.exitFullscreen(in: page)
                browser.closeSelected()
                return true
            case .reopenClosedTab:
                FullScreenControl.exitFullscreen(in: page)
                browser.window?.makeKeyAndOrderFront(nil)
                browser.reopenClosed()
                return true
            case .nextTab:
                FullScreenControl.exitFullscreen(in: page)
                browser.window?.makeKeyAndOrderFront(nil)
                browser.selectAdjacent(1)
                return true
            case .previousTab:
                FullScreenControl.exitFullscreen(in: page)
                browser.window?.makeKeyAndOrderFront(nil)
                browser.selectAdjacent(-1)
                return true
            case .toggleSidebar:
                FullScreenControl.exitFullscreen(in: page)
                browser.window?.makeKeyAndOrderFront(nil)
                browser.toggleSidebar()
                return true
            case .openSplit:
                FullScreenControl.exitFullscreen(in: page)
                browser.window?.makeKeyAndOrderFront(nil)
                browser.showCommandBar(.split())
                return true
            case .separateSplit:
                FullScreenControl.exitFullscreen(in: page)
                browser.separateFocusedPane()
                return true
            case .swapPanes:
                FullScreenControl.exitFullscreen(in: page)
                browser.swapPanes()
                return true
            case .focusPreviousPane:
                FullScreenControl.exitFullscreen(in: page)
                browser.focusAdjacentPane(-1)
                return true
            case .focusNextPane:
                FullScreenControl.exitFullscreen(in: page)
                browser.focusAdjacentPane(1)
                return true
            default:
                return false
            }
        }
        guard shortcut.key.isWholeNumber, shortcut.key != "0", let n = Int(String(shortcut.key)) else { return false }
        switch shortcut.modifiers {
        case [.command]:
            FullScreenControl.exitFullscreen(in: page)
            browser.window?.makeKeyAndOrderFront(nil)
            browser.selectTab(number: n)
            return true
        case [.control]:
            FullScreenControl.exitFullscreen(in: page)
            browser.window?.makeKeyAndOrderFront(nil)
            browser.switchToSpace(number: n)
            return true
        case [.control, .shift] where n <= SplitRecord.maxPanes:
            FullScreenControl.exitFullscreen(in: page)
            browser.window?.makeKeyAndOrderFront(nil)
            browser.focusPane(number: n)
            return true
        default:
            return false
        }
    }

    private static func isReserved(_ event: NSEvent) -> Bool {
        guard let shortcut = Shortcut(event: event) else { return false }
        // New tab, location, close, sidebar, back and forward, reopen, the
        // next and previous tab, split view: wherever they're set.
        if let action = Shortcuts.shared.map.action(for: shortcut) { return action.isReserved }
        // Tab 1–9, space 1–9, split pane 1–n.
        guard shortcut.key.isWholeNumber, shortcut.key != "0" else { return false }
        switch shortcut.modifiers {
        case [.command], [.control]: return true
        case [.control, .shift]: return Int(String(shortcut.key)).map { $0 <= SplitRecord.maxPanes } ?? false
        default: return false
        }
    }

    private static func pageHasKeyboard(_ window: NSWindow?) -> Bool {
        var view = window?.firstResponder as? NSView
        while let current = view {
            if current is WKWebView { return true }
            view = current.superview
        }
        return false
    }
}
