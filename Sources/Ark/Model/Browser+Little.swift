import SwiftUI
import WebKit

/// Little Ark, as Arc's Little Arc: a link opened from another app (a chat,
/// mail) comes up in a small window of its own instead of piling into a
/// space. "Open in Ark" moves it into the main window, loaded as it is;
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

    /// "Open Link in New Window": the page a link opened, on the
    /// configuration WebKit handed over, in a small window of its own. Its
    /// space is the link's, so it's signed in as that page is. False if
    /// there's no way to open a window yet.
    func openLittle(_ webView: WKWebView, openedBy opener: BrowserTab, url: URL?) -> Bool {
        guard let openWindow, !isPrivate else { return false }
        let tab = BrowserTab(spaceID: opener.spaceID, url: url)
        littleTabs[tab.id] = tab
        attach(webView, to: tab)
        openWindow(id: "little", value: tab.id)
        return true
    }

    /// The small window's page joins the main window, at the top of Today.
    func keepLittle(_ id: UUID) {
        guard let tab = littleTabs.removeValue(forKey: id) else { return }
        if activeLittleID == id { activeLittleID = nil }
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
        sleep(tab, keepingState: false)
    }
}
