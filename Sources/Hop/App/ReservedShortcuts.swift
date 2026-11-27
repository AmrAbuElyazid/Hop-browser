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
                isReserved(event) && pageHasKeyboard(event.window)
                    && NSApp.mainMenu?.performKeyEquivalent(with: event) == true
            }
            return handled ? nil : event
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
