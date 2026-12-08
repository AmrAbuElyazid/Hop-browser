import AppKit
import WebKit

enum WebFactory {
    /// A page's own scripts and handlers. Every page gets its own, popups
    /// included, so the blocker can be on for one and off for another.
    static func makeContentController(browser: Browser) -> WKUserContentController {
        let controller = WKUserContentController()
        // Sign-in forms (see Forms) and dynamic translation observer (see PageTranslation),
        // heard only in Hop's own world.
        controller.add(FormsHandler(browser: browser), contentWorld: .defaultClient, name: Forms.handlerName)
        controller.add(TranslationHandler(browser: browser), contentWorld: .defaultClient, name: PageTranslation.handlerName)
        // A page's own picture in picture button, for Hop's floating window (see FloatingVideo).
        controller.add(FloatHandler(browser: browser), contentWorld: .defaultClient, name: FloatingVideo.handlerName)
        standardScripts.forEach(controller.addUserScript)
        // Passkeys' handler, when Hop is signed for them (see Passkeys); their scripts are standard.
        Passkeys.install(in: controller)
        return controller
    }

    static func makeWebView(dataStore: WKWebsiteDataStore, browser: Browser) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.userContentController = makeContentController(browser: browser)
        if let pool = configuration.value(forKey: "processPool") as AnyObject? { SiteLocation.provide(pool) }
        // Sites see Safari, which is what this engine is. Hop registers no
        // message handlers in the page's own world, so pages can't tell it's
        // an app (Google refuses sign-in to apps it spots that way).
        configuration.applicationNameForUserAgent = userAgentName
        // On the Mac, WebKit lets pages open windows without a click unless told otherwise.
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.isElementFullscreenEnabled = true
        configuration.preferences.isFraudulentWebsiteWarningEnabled = true
        configuration.allowsAirPlayForMediaPlayback = true
        return prepare(PageView(frame: .zero, configuration: configuration))
    }

    /// Scripts every page gets, in Hop's own world. The blocker adds its own
    /// on top, and puts these back when it changes a page's set.
    static let standardScripts: [WKUserScript] = [Forms.script, Drafts.script, VideoKeys.script] + FloatingVideo.scripts + Passkeys.scripts

    /// What every page's view gets, popups included (WebKit configures those itself).
    @discardableResult
    static func prepare(_ webView: WKWebView) -> WKWebView {
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        webView.isInspectable = true
        enableInspectElement(webView.configuration.preferences)
        disableBackspaceNavigation(webView.configuration.preferences)
        disableSystemPictureInPicture(webView.configuration.preferences)
        return webView
    }

    /// macOS's own picture in picture (its controls' button, a video's
    /// right-click menu) is off: videos float in Hop's window (FloatingVideo).
    /// Outside WebKit's public interface, so asked for before use.
    private static func disableSystemPictureInPicture(_ preferences: WKPreferences) {
        let set = NSSelectorFromString("_setAllowsPictureInPictureMediaPlayback:")
        guard preferences.responds(to: set) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(preferences.method(for: set), to: Setter.self)(preferences, set, false)
    }

    /// "Inspect Element" in a page's right-click menu. WebKit keeps this
    /// switch outside its public interface, so it's asked for before use;
    /// a WebKit without it just leaves the menu item out.
    private static func enableInspectElement(_ preferences: WKPreferences) {
        guard preferences.responds(to: NSSelectorFromString("_setDeveloperExtrasEnabled:")) else { return }
        preferences.setValue(true, forKey: "developerExtrasEnabled")
    }

    /// WebKit goes back a page when ⌫ is pressed outside a text field,
    /// which loses what you were on to a stray key. ⌘[ goes back.
    private static func disableBackspaceNavigation(_ preferences: WKPreferences) {
        guard preferences.responds(to: NSSelectorFromString("_setBackspaceKeyNavigationEnabled:")) else { return }
        preferences.setValue(false, forKey: "backspaceKeyNavigationEnabled")
    }

    /// Whether a page ignores the pointer moving over it: hovers, the
    /// cursor. For a page under something else (a peek), which WebKit
    /// otherwise keeps answering as if nothing covered it. Outside
    /// WebKit's public interface, so asked for before use.
    static func ignoresPointer(_ webView: WKWebView, _ ignores: Bool) {
        guard webView.responds(to: NSSelectorFromString("_setIgnoresMouseMoveEvents:")) else { return }
        webView.setValue(ignores, forKey: "ignoresMouseMoveEvents")
    }

    static func load(_ url: URL, in webView: WKWebView) {
        if url.isFileURL {
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            webView.load(URLRequest(url: url))
        }
    }

    /// "Version/26.x Safari/605.1.15", with the version of the Safari on this
    /// Mac, since its WebKit is the one every page runs on.
    static let userAgentName = "Version/\(safariVersion) Safari/605.1.15"

    private static var safariVersion: String {
        let places = ["/System/Cryptexes/App/System/Applications/Safari.app", "/Applications/Safari.app"]
        for place in places {
            if let info = NSDictionary(contentsOfFile: place + "/Contents/Info.plist"),
               let version = info["CFBundleShortVersionString"] as? String {
                return version
            }
        }
        return "26.0"
    }
}
