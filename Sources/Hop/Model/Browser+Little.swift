import SwiftUI
import WebKit

/// Little Hop, as Arc's Little Arc: a link opened from another app (a chat,
/// mail) comes up in a small window of its own instead of piling into a
/// space. "Open in Hop" moves it into the main window, loaded as it is;
/// closing the small window lets it go. Its page uses the current space's
/// profile, so it's signed in as you are there.
extension Browser {
    /// A small window's tab, by the window's id.
    func littleTab(_ id: UUID) -> BrowserTab? { littleTabs[id] }

    /// Opens a link in a new small window's tab and returns the window's id.
    func openLittle(_ url: URL) -> UUID {
        let tab = BrowserTab(spaceID: currentSpaceID, url: url)
        littleTabs[tab.id] = tab
        wake(tab)
        return tab.id
    }

    /// The small window's page joins the main window, at the top of Today.
    func keepLittle(_ id: UUID) {
        guard let tab = littleTabs.removeValue(forKey: id) else { return }
        callOffClose(of: tab)
        if activeLittleID == id { activeLittleID = nil }
        // A video floating from it comes back first: its window is going.
        if FloatWindow.shared.holds(tab.webView) { FloatWindow.shared.end() }
        let space = space(tab.spaceID) ?? currentSpace
        tab.spaceID = space.id
        tabs[tab.id] = tab
        space.today.insert(tab.id, at: 0)
        select(tab)
        scheduleSave()
    }

    /// The small window closed without keeping its page.
    func closeLittle(_ id: UUID) {
        guard let tab = littleTabs.removeValue(forKey: id) else { return }
        if activeLittleID == id { activeLittleID = nil }
        closeFind(over: tab)
        sleep(tab, keepingState: false)
    }
}
