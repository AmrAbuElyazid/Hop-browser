import Foundation
import WebKit

/// Which of a tab's downloads are yours, and which its pages start by
/// themselves (those ask first, see `Browser.mayDownload`).
///
/// A download is yours when Hop was opening its address for you, or when you
/// did something for it: a click or key on a page is good for one download
/// from that page's site. That covers an export that takes a while, a page
/// that says its download will start soon, and a sign-in on another site on
/// the way. A click that opens a tab goes with the tab.
///
/// Who starts a download is the frame WebKit names, never the address the
/// tab shows, which is already the file's by then.
final class DownloadGate {
    /// Something you did, good for one download.
    private struct Click {
        /// The site it was on ("example.com" for docs.example.com).
        var site: String
        /// The page, for one with no site.
        let page: Int
    }

    /// The page showing: its host, and the site that's part of.
    private(set) var host = ""
    private(set) var site = ""
    /// Counts the pages this tab has shown.
    private(set) var page = 0
    private var click: Click?
    private var lastInput = Date.distantPast
    private var lastUnseen = Date.distantPast

    /// The load you last had Hop start, and the one under way.
    private var opened: WKNavigation?
    private var loading: WKNavigation?
    /// Who's behind an address: the host of the frame that asked for it, and
    /// whether that was Hop, for you.
    struct Source {
        let url: URL
        var host: String
        var opened = false
        var isPage = false
    }
    /// Addresses asked for and not answered yet, and files not started yet.
    private var asked: [Source] = []
    private var files: [Source] = []

    /// What you've said in this tab about a site's downloads, until you open
    /// a page in it again.
    var answers: [String: Bool] = [:]
    /// Questions the page showing has up, or waiting for another to go, by site.
    var questions: [String: Task<Bool, Never>] = [:]
    /// Downloads waiting on them.
    var waiting = 0

    // MARK: - What you do

    /// A click or a key on the page.
    func input(now: Date = .now) {
        click = Click(site: site, page: page)
        lastInput = now
    }

    /// WebKit says you're behind what a frame (from `host`) is doing. A
    /// click is that frame's then, which the page's view can't tell. With
    /// none, it's a press the view never sees (VoiceOver's); but all a script
    /// does just after a click is put down to you too, and that one has
    /// counted already.
    func acted(in host: String, now: Date = .now) {
        let site = Browser.site(of: Browser.siteKey(host: host))
        if now.timeIntervalSince(lastInput) <= 5 {
            click?.site = site
        } else if now.timeIntervalSince(lastUnseen) > 1.5 {
            click = Click(site: site, page: page)
            lastUnseen = now
        }
    }

    /// Back or Forward: what you clicked was on the page you left.
    func wentBack() { click = nil }

    /// This tab was opened by a click on `opener`'s page, which takes the
    /// click along: a page that opens several gets one. `picked` from Hop's
    /// own menus or viewers, the click was never the page's.
    func follow(_ opener: DownloadGate, picked: Bool) {
        click = picked ? Click(site: opener.site, page: 0) : opener.click
        if !picked { opener.click = nil }
    }

    // MARK: - What the tab loads

    /// You had Hop start a load: an address you typed or picked, or Reload.
    func opened(_ navigation: WKNavigation?) { opened = navigation }

    func started(_ navigation: WKNavigation?) { loading = navigation }

    /// A frame asks for an address (again, for each redirect).
    func asks(for url: URL, from host: String) {
        // Not a file inside its own address, which can be of any length.
        guard url.scheme?.lowercased() != "data" else { return }
        // Past what a busy page has under way at once, the oldest go.
        if asked.count >= 200 { asked.removeFirst(100) }
        asked.append(Source(url: TabController.withoutFragment(url), host: host))
    }

    /// It's answered: who asked. `isPage`: for the page itself, not a frame in it.
    func answered(_ url: URL, isPage: Bool) -> Source {
        let url = TabController.withoutFragment(url)
        var source = asked.lastIndex { $0.url == url }.map { asked.remove(at: $0) } ?? Source(url: url, host: "")
        source.isPage = isPage
        if isPage, let opened { source.opened = opened === loading }
        return source
    }

    /// The answer is a file, about to be saved.
    func brings(_ file: Source) {
        if files.count >= 50 { files.removeFirst() }
        files.append(file)
    }

    func file(at url: URL) -> Source? {
        let url = TabController.withoutFragment(url)
        return files.firstIndex { $0.url == url }.map { files.remove(at: $0) }
    }

    /// `forLink`: the first page of a tab opened by a click, which goes on
    /// being good for a download on the site it was on.
    func showed(host: String, _ navigation: WKNavigation?, forLink: Bool) {
        self.host = host
        site = Browser.site(of: Browser.siteKey(host: host))
        page += 1
        asked = []
        // The last page's questions are on their way out.
        questions = [:]
        answers[""] = nil
        if let opened, opened === navigation {
            answers = [:]
            if !forLink { click = nil }
        }
        opened = nil
        loading = nil
    }

    // MARK: - Whose a download is

    /// Whether a download is yours, which uses the click up. `forLink`: the
    /// tab was opened by a click and has shown nothing else.
    func takes(_ source: Source, forLink: Bool) -> Bool {
        if source.opened, !forLink {
            click = nil
            return true
        }
        guard let click else { return false }
        let asker = Browser.site(of: Browser.siteKey(host: source.host))
        let yours = if forLink {
            true
        } else if click.site.isEmpty {
            asker.isEmpty && click.page == page
        } else {
            // On the site you clicked on, or the page going back there from
            // signing in on another.
            asker == click.site || (source.isPage && site != click.site && Browser.siteName(source.url) == click.site)
        }
        if yours { self.click = nil }
        return yours
    }
}

extension Browser {
    /// Your answer about a site's downloads: remembered, or given in this tab.
    func downloadsAnswer(for host: String, in tab: BrowserTab) -> Bool? {
        // A frame a page has cut off from every site: a no to the page is a
        // no to that. A yes isn't, as it could be anyone's.
        if host.isEmpty, !tab.downloads.host.isEmpty, downloadsAnswer(for: tab.downloads.host, in: tab) == false { return false }
        let key = Self.siteKey(host: host)
        let remembered = sites[key]?.downloads, here = tab.downloads.answers[Self.site(of: key)]
        // There only a no counts, whichever it is.
        if isExcepted(host: key, in: tab) { return remembered == false || here == false ? false : nil }
        return remembered ?? here
    }

    /// The site panel's answer, or a remembered one: it counts from now on in
    /// every tab, whatever was said in one before.
    func setDownloads(_ value: Bool?, for key: String) {
        updateSite(key) { $0.downloads = value }
        for tab in everyWindowsPages { tab.downloads.answers[Self.site(of: key)] = nil }
    }

    /// Whether a page may save a file it started downloading by itself:
    /// your answer, or a card over the page asks. All a site starts
    /// meanwhile wait for the same one. A page you can't see may not.
    func mayDownload(_ name: String, for host: String, in tab: BrowserTab) async -> Bool {
        if let answer = downloadsAnswer(for: host, in: tab) { return answer }
        let gate = tab.downloads, key = Self.siteKey(host: host)
        if let asking = gate.questions[key] {
            guard gate.waiting < 20 else { return false }
            gate.waiting += 1
            defer { gate.waiting -= 1 }
            return await asking.value
        }
        let asking = Task { await askForDownloads(name, key: key, in: tab) }
        gate.questions[key] = asking
        let allowed = await asking.value
        if gate.questions[key] == asking { gate.questions[key] = nil }
        return allowed
    }

    private func askForDownloads(_ name: String, key: String, in tab: BrowserTab) async -> Bool {
        let gate = tab.downloads, page = gate.page
        // The tab a click opened only for this file is on its way out.
        for _ in 0..<10 where !canAskForDownloads(tab) { try? await Task.sleep(for: .milliseconds(50)) }
        while gate.page == page, canAskForDownloads(tab) {
            // Another question is up (the camera, say): after it.
            if pageQuestion != nil {
                try? await Task.sleep(for: .milliseconds(100))
                continue
            }
            // Answered meanwhile, in the site panel or for the site's other pages.
            if let answer = downloadsAnswer(for: key, in: tab) { return answer }
            let answer = await ask(.download(name: name), site: key, tab: tab)
            if answer.answered {
                if answer.remember {
                    setDownloads(answer.allowed, for: key)
                } else if !(answer.allowed && isExcepted(host: key, in: tab)) {
                    gate.answers[Self.site(of: key)] = answer.allowed
                }
                return answer.allowed
            }
            // One that took its place is up now; with none, the page went.
            if pageQuestion == nil { return false }
        }
        return false
    }

    private func canAskForDownloads(_ tab: BrowserTab) -> Bool {
        guard let webView = tab.webView, littleTabs[tab.id] === tab || isShowing(tab), !isCovered(tab) else { return false }
        return TabController.windowToAsk(over: webView) != nil
    }
}
