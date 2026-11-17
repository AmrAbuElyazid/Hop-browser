import AppKit
import WebKit

enum WebFactory {
    static func makeWebView(dataStore: WKWebsiteDataStore) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        // Sites see Safari, which is what this engine is. Ark registers no
        // message handlers in the page's own world, so pages can't tell it's
        // an app (Google refuses sign-in to apps it spots that way).
        configuration.applicationNameForUserAgent = userAgentName
        // On the Mac, WebKit lets pages open windows without a click unless told otherwise.
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.isElementFullscreenEnabled = true
        configuration.preferences.isFraudulentWebsiteWarningEnabled = true
        configuration.allowsAirPlayForMediaPlayback = true
        return prepare(WKWebView(frame: .zero, configuration: configuration))
    }

    /// What every page's view gets, popups included (WebKit configures those itself).
    @discardableResult
    static func prepare(_ webView: WKWebView) -> WKWebView {
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        webView.isInspectable = true
        return webView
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
