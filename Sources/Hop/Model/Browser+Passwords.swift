import SwiftUI
import WebKit

/// What the password bar over the page is offering.
enum PasswordOffer: Equatable {
    /// Saved sign-ins for the focused form's site.
    case fill(host: String, accounts: [Credential])
    /// A sign-in just sent: save it, or update the one saved.
    case save(Credential, password: String, update: Bool)
}

/// Where a fill would go: the page and the frame whose form asked.
struct FillTarget {
    weak var webView: WKWebView?
    let frame: WKFrameInfo
}

extension Browser {
    func signInFocused(host: String, frame: WKFrameInfo, in webView: WKWebView) {
        guard let tab = pageTab, webView === tab.webView else { return }
        // Never offer saved passwords on agent-controlled tabs.
        if liveAgentServer?.shouldSuppressPasswordUI(for: tab, in: self) == true { return }
        let accounts = Passwords.credentials(for: host)
        guard !accounts.isEmpty else { return }
        // One to save here stays up; one over another page makes way.
        if case .save = passwordOffer, offersPassword(over: tab) { return }
        fillTarget = FillTarget(webView: webView, frame: frame)
        hidingFillOffer?.cancel()
        passwordTabID = tab.id
        withAnimation(.snappy(duration: 0.18)) { passwordOffer = .fill(host: host, accounts: accounts) }
    }

    /// The focus left the form; the offer goes a moment later, unless the
    /// focus comes back or the bar is used.
    func signInBlurred() {
        guard case .fill = passwordOffer else { return }
        hidingFillOffer?.cancel()
        hidingFillOffer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self, case .fill = self.passwordOffer else { return }
            withAnimation(.snappy(duration: 0.18)) { self.passwordOffer = nil }
        }
    }

    /// Fills the frame that asked, if it's still the page in front, still on
    /// the site the password is for, and no agent has the tab.
    func fill(_ credential: Credential) {
        defer { withAnimation(.snappy(duration: 0.18)) { passwordOffer = nil } }
        guard let target = fillTarget, let webView = target.webView, let tab = pageTab, webView === tab.webView,
              liveAgentServer?.shouldSuppressPasswordUI(for: tab, in: self) != true,
              target.frame.securityOrigin.host.lowercased() == credential.host, Forms.allowed(target.frame.securityOrigin),
              let secret = Passwords.password(for: credential) else { return }
        let frame = target.frame
        Task {
            _ = try? await webView.callAsyncJavaScript(Forms.fill,
                                                       arguments: ["username": credential.username, "secret": secret,
                                                                   "host": credential.host],
                                                       in: frame, contentWorld: .defaultClient)
        }
    }

    func signInSent(host: String, username: String, password: String, in webView: WKWebView) {
        // Private windows keep nothing; sites you said never to stay that way.
        guard !isPrivate, !prefs(for: URL(string: "https://" + host)).neverSavePasswords else { return }
        // Only from the page you're in: a tab in the background, or one under a
        // peek or another window, doesn't put an offer over the one you're using.
        guard let tab = pageTab, webView === tab.webView else { return }
        // Never offer to save passwords submitted on agent-controlled tabs.
        if liveAgentServer?.shouldSuppressPasswordUI(for: tab, in: self) == true { return }
        let credential = Credential(host: host, username: username)
        let saved = Passwords.password(for: credential)
        guard saved != password else { return }
        // With no name it may well be another account's, so it never takes the
        // place of the one saved.
        guard saved == nil || !username.isEmpty else { return }
        if case .save(let pending, let pendingPassword, _) = passwordOffer, pending == credential, pendingPassword == password,
           passwordTabID == tab.id { return }
        hidingFillOffer?.cancel()
        passwordTabID = tab.id
        passwordSaveFailed = false
        withAnimation(.snappy(duration: 0.18)) { passwordOffer = .save(credential, password: password, update: saved != nil) }
    }

    /// Saves the offered password. If the Keychain won't take it, the offer
    /// stays, saying so, to try again.
    func savePassword() {
        guard case .save(let credential, let password, _) = passwordOffer else { return }
        // Another window may have saved one with no name since the offer: that
        // one stays as it is.
        let kept = credential.username.isEmpty ? Passwords.password(for: credential) : nil
        guard kept.map({ $0 == password }) ?? Passwords.save(password, for: credential) else {
            passwordSaveFailed = true
            return
        }
        passwordSaveFailed = false
        withAnimation(.snappy(duration: 0.18)) { passwordOffer = nil }
    }

    func neverSavePasswords() {
        guard case .save(let credential, _, _) = passwordOffer else { return }
        if let key = Self.siteKey(URL(string: "https://" + credential.host)) {
            updateSite(key) { $0.neverSavePasswords = true }
        }
        withAnimation(.snappy(duration: 0.18)) { passwordOffer = nil }
    }

    /// The page moved on: an offer to fill its old form goes, and so do its
    /// article in Reader and its source.
    func pageNavigated(_ tab: BrowserTab) {
        closePageViews(of: tab)
        guard tab.id == passwordTabID, case .fill = passwordOffer else { return }
        fillTarget = nil
        passwordOffer = nil
    }

    /// `tab`'s page is going (a peek closed, say): an offer to fill its form
    /// goes with it. One to save what you signed in with stays.
    func dropFillOffer(for tab: BrowserTab) {
        guard case .fill = passwordOffer, let page = fillTarget?.webView, page === tab.webView else { return }
        fillTarget = nil
        dismissPasswordOffer()
    }

    /// Whether the password card is over this page: the one it's for. An offer
    /// to save outlasts a peek or a Little Hop window; the main window has it then.
    func offersPassword(over tab: BrowserTab) -> Bool {
        guard passwordOffer != nil else { return false }
        if allPages.contains(where: { $0.id == passwordTabID }) { return tab.id == passwordTabID }
        return tab === selectedTab
    }

    /// The main window shows something else: the card over its page goes. A
    /// Little Hop window's stays.
    func dropMainPasswordOffer() {
        guard passwordTabID.flatMap({ littleTabs[$0] }) == nil else { return }
        fillTarget = nil
        passwordOffer = nil
    }

    func dismissPasswordOffer() {
        withAnimation(.snappy(duration: 0.18)) { passwordOffer = nil }
    }
}
