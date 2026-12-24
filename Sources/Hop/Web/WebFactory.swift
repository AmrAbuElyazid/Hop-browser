import AppKit
import WebKit

enum WebFactory {
    /// One shared process pool for Hop's pages so WebKit coordinates process
    /// reuse, geolocation, and media sessions instead of cold-starting a pool
    /// per tab. Kept as `AnyObject` to avoid the deprecated `WKProcessPool`
    /// symbol warning while still wiring `SiteLocation`.
    static let sharedProcessPool: AnyObject? = {
        let pool = WKWebViewConfiguration().value(forKey: "processPool") as AnyObject?
        if let pool { SiteLocation.provide(pool) }
        return pool
    }()

    /// A page's own scripts and handlers. Every page gets its own, popups
    /// included, so the blocker can be on for one and off for another.
    static func makeContentController(browser: Browser) -> WKUserContentController {
        let controller = WKUserContentController()
        // Sign-in forms (see Forms), dynamic translation (see PageTranslation),
        // floating video (see FloatingVideo), media coordination (see MediaCoordinator),
        // selected text (see CopyOnSelect) and what's selected as the
        // right-click menu opens (see MenuSelection), heard strictly in Hop's own world.
        controller.add(FormsHandler(browser: browser), contentWorld: .defaultClient, name: Forms.handlerName)
        controller.add(TranslationHandler(browser: browser), contentWorld: .defaultClient, name: PageTranslation.handlerName)
        controller.add(FloatHandler(browser: browser), contentWorld: .defaultClient, name: FloatingVideo.handlerName)
        controller.add(MediaHandler(browser: browser), contentWorld: .defaultClient, name: MediaCoordinator.handlerName)
        controller.add(CopyOnSelectHandler(browser: browser), contentWorld: .defaultClient, name: CopyOnSelect.handlerName)
        controller.add(MenuSelectionHandler(), contentWorld: .defaultClient, name: MenuSelection.handlerName)
        standardScripts.forEach(controller.addUserScript)
        // Passkeys' handler, when Hop is signed for them (see Passkeys); their scripts are standard.
        Passkeys.install(in: controller)
        return controller
    }

    static func makeWebView(dataStore: WKWebsiteDataStore, browser: Browser) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        if let pool = sharedProcessPool { configuration.setValue(pool, forKey: "processPool") }
        configuration.websiteDataStore = dataStore
        configuration.userContentController = makeContentController(browser: browser)
        // Sites see Safari, which is what this engine is. Hop registers no
        // message handlers in the page's own world, so pages can't tell it's
        // an app (Google refuses sign-in to apps it spots that way).
        configuration.applicationNameForUserAgent = userAgentName
        // On the Mac, WebKit lets pages open windows without a click unless told otherwise.
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.isElementFullscreenEnabled = true
        configuration.preferences.isFraudulentWebsiteWarningEnabled = true
        configuration.allowsAirPlayForMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = browser.settings.autoplay.mediaTypes
        return prepare(PageView(frame: .zero, configuration: configuration))
    }

    /// Scripts every page gets, in Hop's own world. The blocker adds its own
    /// on top, and puts these back when it changes a page's set.
    static let standardScripts: [WKUserScript] = [Forms.script, Drafts.script, KeptScroll.script, VideoKeys.script, MediaCoordinator.watchScript, CopyOnSelect.script, MenuSelection.script]
        + FloatingVideo.scripts + Passkeys.scripts

    /// What every page's view gets, popups included (WebKit configures those itself).
    @discardableResult
    static func prepare(_ webView: WKWebView) -> WKWebView {
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        webView.isInspectable = true
        enableInspectElement(webView.configuration.preferences)
        disableBackspaceNavigation(webView.configuration.preferences)
        disableSystemPictureInPicture(webView.configuration.preferences)
        keepKeyboardFromPage(webView)
        return webView
    }

    /// A page that focuses one of its fields has WebKit give it the keyboard,
    /// even while you type in the command bar or on another tab's page, and
    /// the rest of what you type goes to it. Only you (a click, Tab) and Hop
    /// (showing a page, closing the command bar) give a page the keyboard;
    /// what it focused itself is where typing then lands. Outside WebKit's
    /// public interface, so asked for before use.
    private static func keepKeyboardFromPage(_ webView: WKWebView) {
        let set = NSSelectorFromString("_setShouldSuppressFirstResponderChanges:")
        guard webView.responds(to: set) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(webView.method(for: set), to: Setter.self)(webView, set, true)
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

    @discardableResult
    static func load(_ url: URL, in webView: WKWebView, referer: String? = nil) -> WKNavigation? {
        if url.isFileURL {
            return webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            var request = URLRequest(url: url)
            request.setValue(referer, forHTTPHeaderField: "Referer")
            return webView.load(request)
        }
    }

    /// "Version/27.x Safari/605.1.15", with the version of the Safari on this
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
        return "27.0"
    }
}
