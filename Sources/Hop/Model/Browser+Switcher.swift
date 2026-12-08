import AppKit
import SwiftUI
import WebKit

/// ⌃Tab, as in Arc: back to the tab you were on last. Holding ⌃ and
/// pressing Tab again walks further back through the space's tabs in the
/// order you used them (⇧ goes the other way); letting go of ⌃ picks one.
extension Browser {
    /// The browser of the main or private window in front.
    nonisolated(unsafe) static weak var front: Browser?

    /// The current space's tabs you've been on, most recently first, with
    /// those opened behind the page (see Space.recent). A tab you've never
    /// opened (an imported bookmark, say) isn't among them.
    var recentTabs: [BrowserTab] {
        let space = currentSpace
        let mine = Set(space.allTabIDs)
        return space.recent.filter(mine.contains).compactMap { tabs[$0] }
    }

    /// Recent tabs collapsed for ⌃Tab: each split appears once as its most
    /// recently focused member, so ⌃Tab never jumps to a pane already on screen.
    var switcherEntries: [BrowserTab] {
        let space = currentSpace
        let recent = recentTabs
        let ordered = selectedTab.map { tab in [tab] + recent.filter { $0 !== tab } } ?? recent
        var seenSplits = Set<UUID>()
        return ordered.filter { tab in
            guard let split = split(containing: tab.id, in: space) else { return true }
            return seenSplits.insert(split.id).inserted
        }
    }

    /// ⌃Tab pressed (again): one step further back, or forward with ⇧.
    func switcherStep(backwards: Bool) {
        let entries = switcherEntries
        guard entries.count > 1 else { return }
        if switcher == nil {
            switcher = Switcher(tabs: entries.map(\.id), index: 0)
        }
        guard var current = switcher else { return }
        current.index = (current.index + (backwards ? -1 : 1) + current.tabs.count) % current.tabs.count
        switcher = current
    }

    /// ⌃ let go: the chosen tab comes forward.
    func switcherCommit() {
        guard let chosen = switcher else { return }
        switcher = nil
        if let tab = tabs[chosen.tabs[chosen.index]], tab !== selectedTab { select(tab) }
    }

    func switcherCancel() {
        switcher = nil
        focusPage()
    }
}

/// The ⌃Tab list: the tabs in the order you used them, and where you are in it.
struct Switcher: Equatable {
    var tabs: [UUID]
    var index: Int
}

/// Watches the keyboard for ⌃Tab and the release of ⌃, before the page sees them.
enum SwitcherKeys {
    private static var monitor: Any?

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            let consumed = MainActor.assumeIsolated { () -> Bool in
                let browsers = Browser.windowed.allObjects
                let open = browsers.first { $0.switcher != nil }
                if event.type == .flagsChanged {
                    if let open, !event.modifierFlags.contains(.control) { open.switcherCommit() }
                    return false
                }
                // The browser of the window taking the keys (main, private, or
                // WebKit's HTML5 fullscreen window for one of its pages).
                // In Little Hop's, Settings or a sheet, ⌃Tab is theirs.
                let window = event.window ?? NSApp.keyWindow
                let owner = open.map { FullScreenControl.Owner(browser: $0, fullscreenTab: nil, fullscreenPage: nil) }
                    ?? FullScreenControl.owning(window: window)
                guard let owner else { return false }
                let browser = owner.browser
                let flags = event.modifierFlags.intersection([.command, .control, .option])
                if event.keyCode == 48, flags == .control {   // Tab
                    let backwards = event.modifierFlags.contains(.shift)
                    if let page = owner.fullscreenPage {
                        FullScreenControl.exitFullscreen(in: page) {
                            browser.window?.makeKeyAndOrderFront(nil)
                            browser.switcherStep(backwards: backwards)
                            // If ⌃ was released before fullscreen finished exiting, commit immediately.
                            if !NSEvent.modifierFlags.contains(.control) {
                                browser.switcherCommit()
                            }
                        }
                    } else {
                        browser.switcherStep(backwards: backwards)
                    }
                    return true
                }
                if browser.switcher != nil, event.keyCode == 53 {   // Escape
                    browser.switcherCancel()
                    return true
                }
                return false
            }
            return consumed ? nil : event
        }
    }
}
