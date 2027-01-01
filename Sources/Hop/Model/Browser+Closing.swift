import AppKit
import SwiftUI
import WebKit

/// A tab you've asked to close, while its page decides whether it may go.
final class TabClosing {
    fileprivate let reply: (Bool) -> Void
    fileprivate let since = ContinuousClock.now
    /// Closes it anyway, if the page doesn't answer.
    fileprivate var givesUp: Task<Void, Never>?
    fileprivate var isChecking = false
    /// It's an agent closing it: a page that asks stays, and you aren't asked.
    let isForAgent: Bool
    /// WebKit was asking the page already, for an agent or a close called off
    /// since, so it asks twice.
    fileprivate let asksTwice: Bool

    fileprivate init(isForAgent: Bool = false, asksTwice: Bool = false, reply: @escaping (Bool) -> Void) {
        self.isForAgent = isForAgent
        self.asksTwice = asksTwice
        self.reply = reply
    }

    /// The page has something to ask you: there's no hurry any more.
    func isAsking() { givesUp?.cancel() }
}

/// Closing by hand: ⌘W, a tab's close button, Archive Tab and the like. A
/// page with something not saved asks first, as it does before you leave it
/// for another. Most answer at once. One that's stuck goes after five seconds,
/// or as you ask again after one: no sooner, as a page can be slow to answer
/// on a busy Mac, and going then would lose what it had to ask about. What Hop
/// closes itself uses `close`.
extension Browser {
    func askToClose(_ tab: BrowserTab) { askToClose([tab]) }

    /// Several at once, a split's say: all of them, or none if you stay on one.
    func askToClose(_ tabs: [BrowserTab]) {
        let tabs = tabs.filter(\.canClose)
        askPages(of: tabs) { [weak self] in tabs.forEach { self?.close($0, animated: true) } }
    }

    /// Archiving by hand asks as closing does. The timer doesn't come here:
    /// it leaves alone a tab with something typed. A peek is asked first, as
    /// it closes when another tab comes to the front.
    func askToArchive(_ tab: BrowserTab) {
        askAll({ [weak self] in [self?.peek, tab].compactMap(\.self) }) { [weak self] in self?.archiveTab(tab) }
    }

    /// All the unpinned tabs of a space, or none if you stay on one.
    func askToClearToday(_ space: Space) {
        let asked = space.today.compactMap { tabs[$0] }
        askAll({ [weak self] in
            [self?.peek].compactMap(\.self) + asked.filter { self?.tabs[$0.id] === $0 && space.today.contains($0.id) }
        }) { [weak self] in self?.clearToday(asked, in: space) }
    }

    /// The same for a split of pinned tabs, which unload together.
    func askToUnload(_ split: SplitRecord, in space: Space, asked: [UUID] = []) {
        let asking = split.tabIDs.filter { !asked.contains($0) }
        askPages(of: asking.compactMap { tabs[$0] }) { [weak self] in
            // As it is by now.
            guard let self, let split = self.split(id: split.id, in: space), self.isAllPinned(split, in: space) else { return }
            // One that joined it meanwhile hasn't been asked yet.
            let asked = asked + asking
            guard split.tabIDs.allSatisfy(asked.contains) else { return self.askToUnload(split, in: space, asked: asked) }
            withAnimation(Motion.slide(0.22)) { self.unloadPinnedSplit(split, in: space) }
        }
    }

    /// What Close Other Tabs closes: the rest of Today in the tab's space. Its
    /// split stays with it, and one with a pinned tab or favorite in it stays
    /// as it is.
    func otherTabs(than tab: BrowserTab) -> [BrowserTab] {
        guard let space = space(tab.spaceID), space.today.contains(tab.id) else { return [] }
        let shared = space.sharedTabIDs
        let staying = space.splits.filter { $0.tabIDs.contains(tab.id) || !shared.isDisjoint(with: $0.tabIDs) }
        let kept = Set(staying.flatMap(\.tabIDs) + [tab.id])
        return space.today.filter { !kept.contains($0) }.compactMap { tabs[$0] }
    }

    /// Asks them as `askToClose` does: all of them close, or none. A peek is
    /// asked too, even over the tab that stays: it closes when a page behind
    /// it comes to the front to ask.
    func closeOtherTabs(than tab: BrowserTab) {
        let asked = otherTabs(than: tab)
        guard !asked.isEmpty else { return }
        // As it is by now: one pinned meanwhile stays.
        let others = { [weak self] in self?.otherTabs(than: tab).filter { other in asked.contains { $0 === other } } ?? [] }
        askAll({ [weak self] in [self?.peek].compactMap(\.self) + others() }) { [weak self] in
            guard let self, let space = self.space(tab.spaceID) else { return }
            let leaving = others()
            // Or closing the one in front would open the next, only to close that too.
            if leaving.contains(where: { $0.id == space.selectedTabID }) { self.reselect(tab, in: space) }
            // The last one first: ⇧⌘T then puts them back at the end in the order they were.
            leaving.reversed().forEach { self.close($0, animated: true) }
        }
    }

    /// Asks the pages that are leaving, then any that turned up while those
    /// were deciding (a tab you woke, a peek you opened), until all have had
    /// their say.
    private func askAll(_ leaving: @escaping () -> [BrowserTab], asked: [WKWebView] = [], then go: @escaping () -> Void) {
        let pages = leaving().filter { tab in tab.webView.map { !asked.contains($0) } ?? false }
        guard !pages.isEmpty else { return go() }
        let views = pages.compactMap(\.webView)
        askPages(of: pages) { [weak self] in self?.askAll(leaving, asked: asked + views, then: go) }
    }

    /// Asks each tab's page in turn whether it may go, then does it.
    private func askPages(of asked: [BrowserTab], then go: @escaping () -> Void) {
        // A question is up: it's for you to answer.
        if asked.contains(where: \.askingToLeave) { return }
        // You get your say, whatever an agent was told.
        for tab in asked where tab.closing?.isForAgent == true { callOffClose(of: tab) }
        // Asked again: without waiting any longer, if it's had its chance.
        // The others haven't, and still get to ask.
        let waiting = asked.filter { $0.closing != nil }
        if !waiting.isEmpty {
            guard waiting.compactMap(\.closing).allSatisfy({ ContinuousClock.now - $0.since > .seconds(1) }) else { return }
            for tab in waiting {
                forgetClosing(tab)
                ignoreClose(of: tab)
            }
            return askPages(of: asked.filter { tab in !waiting.contains { $0 === tab } }, then: go)
        }
        guard let next = asked.firstIndex(where: { $0.webView?.closesAtOnce() == false }) else { return go() }
        let tab = asked[next], rest = Array(asked[(next + 1)...])
        let closing = TabClosing(asksTwice: tab.ignoringClose != nil) { [weak self] goes in if goes { self?.askPages(of: rest, then: go) } }
        tab.closing = closing
        tab.ignoringClose = nil
        closing.givesUp = Task { [weak self, weak tab] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self, let tab, tab.closing === closing else { return }
            self.answerClose(tab, true)
        }
    }

    /// Closes a tab for an agent, and says whether it did. Its page stays if
    /// it asks first, doesn't answer in five seconds, or is no longer the
    /// agent's to close by then.
    func closeForAgent(_ tab: BrowserTab, ifStill isAllowed: @escaping () -> Bool) async -> Bool {
        guard tab.closing == nil, !tab.askingToLeave else { return false }
        tab.usedByAgent = true
        guard tab.webView?.closesAtOnce() == false else { close(tab); return true }
        var isClosed = false
        let closing = TabClosing(isForAgent: true, asksTwice: tab.ignoringClose != nil) { [weak self, weak tab] goes in
            guard goes, let self, let tab, isAllowed() else { return }
            self.close(tab)
            isClosed = true
        }
        tab.closing = closing
        tab.ignoringClose = nil
        let deadline = ContinuousClock.now + .seconds(5)
        while tab.closing === closing, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if tab.closing === closing { callOffClose(of: tab) }
        return isClosed
    }

    /// WebKit says the page may go. It says so when the page has nothing to
    /// ask, but also when the page hasn't answered in 50 ms, as one that's
    /// busy for a moment doesn't; it asks all the same once it can. So the
    /// page is asked something else, which it only gets to after that.
    func pageMayGo(_ tab: BrowserTab) {
        guard let closing = tab.closing, let webView = tab.webView, !closing.isChecking, !tab.askingToLeave else { return }
        closing.isChecking = true
        webView.evaluateJavaScript("1", in: nil, in: .defaultClient) { [weak self, weak tab] _ in
            guard let self, let tab, tab.closing === closing, !tab.askingToLeave else { return }
            self.answerClose(tab, true)
        }
    }

    /// The page may go, or you chose to stay on it.
    func answerClose(_ tab: BrowserTab, _ goes: Bool) {
        guard let closing = tab.closing else { return }
        forgetClosing(tab)
        closing.reply(goes)
        // Still here, as another of its split is being asked: that decides
        // for both, not WebKit saying this one may go. Or you stayed, and the
        // page is about to ask again: you've answered.
        if tab.closing == nil, goes || closing.asksTwice { ignoreClose(of: tab) }
    }

    /// What WebKit has yet to say about closing a tab counts for nothing. It
    /// can't be told, so until its page gets to something asked after that.
    private func ignoreClose(of tab: BrowserTab) {
        guard let webView = tab.webView else { return }
        let ignoring = UUID()
        tab.ignoringClose = ignoring
        webView.evaluateJavaScript("1", in: nil, in: .defaultClient) { [weak tab] _ in
            if tab?.ignoringClose == ignoring { tab?.ignoringClose = nil }
        }
    }

    /// The tab isn't to be closed after all: it went to another window, or a
    /// peek was kept.
    func callOffClose(of tab: BrowserTab) {
        guard tab.closing != nil else { return }
        if !tab.askingToLeave { ignoreClose(of: tab) }
        forgetClosing(tab)
        endDialog(of: tab)
        tab.askingToLeave = false
    }

    func forgetClosing(_ tab: BrowserTab) {
        tab.closing?.givesUp?.cancel()
        tab.closing = nil
    }

    /// A tab's dialog goes with it, not left up over the next one.
    func endDialog(of tab: BrowserTab) {
        guard let dialog = tab.dialog, let window = dialog.sheetParent else { return }
        if let panel = dialog as? NSSavePanel { panel.cancel(nil) } else { window.endSheet(dialog, returnCode: .abort) }
    }

    /// ⌘W with a sheet in front: if it's a page's dialog, its tab closes,
    /// whichever window or pane that's in.
    static func closeTab(showing dialog: NSWindow) {
        for browser in all.allObjects {
            guard let tab = browser.allPages.first(where: { $0.dialog === dialog }) else { continue }
            if !tab.askingToLeave { browser.close(tab, animated: true) }
            return
        }
    }
}
