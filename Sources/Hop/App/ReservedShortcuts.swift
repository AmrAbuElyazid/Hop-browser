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
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        switch flags {
        case [.command]:
            // New tab, location, close, sidebar, back, forward, tab 1–9.
            return ["t", "l", "w", "s", "[", "]", "1", "2", "3", "4", "5", "6", "7", "8", "9"].contains(key)
        case [.command, .shift]:
            // Reopen tab, previous and next tab, pin.
            return ["t", "[", "]", "{", "}"].contains(key)
        case [.control]:
            // Spaces.
            return ["1", "2", "3", "4", "5", "6", "7", "8", "9"].contains(key)
        case [.control, .shift]:
            // Split view: =, -, [, ], \, 1–3 (matched by hardware keyCode because
            // Shift turns them into +, _, {, }, |, !, @, #).
            return [24, 27, 33, 30, 42, 18, 19, 20].contains(event.keyCode)
        default:
            return false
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
