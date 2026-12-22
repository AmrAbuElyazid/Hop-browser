import AppKit
import SwiftUI
import WebKit

/// Peek, Arc's way: a link opens in a card over the page you're on, which
/// stays where it was underneath. ⇧-click any link; a plain click in a
/// pinned tab on a link to another site, so the pinned tab stays the page it
/// was pinned for. "Open in Tab" keeps it as a tab, loaded as it is.
///
/// The peek is a tab of its own, only not in the sidebar and not saved.
extension Browser {
    /// The page commands act on: the peek while it's open, else the selected tab.
    var pageTab: BrowserTab? {
        if let little = activeLittleID.flatMap({ littleTabs[$0] }) { return little }
        return peek ?? selectedTab
    }

    func peek(_ url: URL, from opener: BrowserTab, referer: String? = nil) {
        closePeek()
        answerQuestion(.unanswered)
        let tab = BrowserTab(spaceID: opener.spaceID, url: url)
        tab.followsLink = true
        tab.referer = referer
        withAnimation(.snappy(duration: 0.22)) { peek = tab }
        wake(tab)
    }

    /// A window a pinned tab's page asked for on a click, in a peek. Built on
    /// the configuration WebKit hands over, so the page loads into it and
    /// the one that asked keeps it as its opener.
    func peekPopup(_ configuration: WKWebViewConfiguration, from opener: BrowserTab, url: URL?) -> WKWebView {
        closePeek()
        answerQuestion(.unanswered)
        let tab = BrowserTab(spaceID: opener.spaceID, url: url)
        tab.followsLink = true
        configuration.userContentController = WebFactory.makeContentController(browser: self)
        Blocker.shared.tune(configuration.userContentController, on: blocksAds(on: url))
        let webView = WebFactory.prepare(PageView(frame: .zero, configuration: configuration))
        attach(webView, to: tab)
        withAnimation(.snappy(duration: 0.22)) { peek = tab }
        return webView
    }

    /// The peek becomes a tab at the top of Today, without loading again.
    func keepPeek() {
        guard let tab = peek, let space = space(tab.spaceID) else { return }
        withAnimation(.snappy(duration: 0.22)) {
            tab.openedFrom = space.selectedTabID
            tabs[tab.id] = tab
            space.today.insert(tab.id, at: 0)
            peek = nil
            select(tab)
        }
        scheduleSave()
    }

    /// The peek becomes a tab and opens straight into a split beside the current tab.
    func keepPeekInSplit() {
        guard let tab = peek, let space = space(tab.spaceID) else { return }
        let anchor = selectedTab?.spaceID == space.id ? selectedTab : nil
        withAnimation(.snappy(duration: 0.22)) {
            tabs[tab.id] = tab
            space.today.insert(tab.id, at: 0)
            peek = nil
            if let anchor {
                openInSplit(tab, beside: anchor, placement: .trailing, focusIncoming: true)
            } else {
                select(tab)
                scheduleSave()
            }
        }
    }

    func closePeek() {
        guard let tab = peek else { return }
        closePageViews(of: tab)
        withAnimation(.snappy(duration: 0.22)) { peek = nil }
        sleep(tab, keepingState: false)
        flushPendingTranslations(for: shownTabs(in: currentSpace))
        focusPage()
    }

    /// The pages on screen under a peek ignore the pointer while it's open:
    /// WebKit would otherwise keep showing their hovers and cursors, for
    /// pages a click doesn't reach.
    func coverPages(_ covered: Bool) {
        if covered {
            for tab in shownTabs(in: currentSpace).compactMap({ tabs[$0] }) {
                if tab.hoveredLink != nil { tab.hoveredLink = nil }
                if let page = tab.webView {
                    WebFactory.ignoresPointer(page, true)
                    coveredPages.add(page)
                }
            }
        } else {
            coveredPages.allObjects.forEach { WebFactory.ignoresPointer($0, false) }
            coveredPages.removeAllObjects()
        }
    }

    /// Whether a plain click in a pinned tab should peek: a web link to
    /// another site. Links within the site stay in the tab, so moving
    /// around Gmail or Notion is undisturbed.
    func peeksFromPin(_ url: URL, in tab: BrowserTab, on page: URL?) -> Bool {
        guard settings.peekFromPins, tab.isPinned, peek == nil,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let there = url.host()?.lowercased(), let here = page?.host()?.lowercased() else { return false }
        return Self.site(of: there) != Self.site(of: here)
    }

    /// The part of a host a site is known by: "mail.google.com" → "google.com",
    /// "news.bbc.co.uk" → "bbc.co.uk". A short rule, not the full public
    /// suffix list: good enough to tell one site's links from another's.
    nonisolated static func site(of host: String) -> String {
        let labels = host.split(separator: ".")
        guard labels.count > 2 else { return host }
        let twoPart: Set<String> = ["co", "com", "org", "net", "ac", "gov", "edu", "ne", "or"]
        let keep = labels[labels.count - 2].count <= 3 && twoPart.contains(String(labels[labels.count - 2])) ? 3 : 2
        return labels.suffix(keep).joined(separator: ".")
    }
}
