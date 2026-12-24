import AppKit
import WebKit

/// What a tab shows when its page can't open (offline, no such site, a bad
/// certificate) or keeps crashing: a short card saying why, with Try Again,
/// instead of a blank page. The address stays the page's, so Reload (and
/// the card's button) tries it again.
enum PageError {
    enum Kind {
        case failed(Error)
        case crashed
    }

    /// Loads that end without an error worth showing: stopped, replaced by
    /// another, turned into a download, or handed to another app.
    static func shouldShow(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return false }
        // WebKit's: the load became a download or another app's (102), or a plug-in took it (204).
        if error.domain == "WebKitErrorDomain", [102, 204].contains(error.code) { return false }
        return true
    }

    /// The address that failed.
    static func failingURL(_ error: Error) -> URL? {
        (error as NSError).userInfo[NSURLErrorFailingURLErrorKey] as? URL
    }

    /// The card's own address, so no site's page can reach into it. At
    /// about:blank, one that opened the window could write in the card,
    /// under the address that failed. No page can go here itself (see
    /// TabController.decidePolicy).
    static let cardURL = URL(string: "hop-error://card")!

    /// Shows the card for `url` in its page's view.
    static func show(_ kind: Kind, for url: URL?, in webView: WKWebView) {
        guard let url else { return }
        (webView as? PageView)?.failedURL = url
        (webView as? PageView)?.showingError = true
        let alternate = NSSelectorFromString("_loadAlternateHTMLString:baseURL:forUnreachableURL:")
        if webView.responds(to: alternate) {
            // WebKit's own way for an error page: the address and the history
            // stay the page's, and reloading tries the page again.
            typealias Load = @convention(c) (AnyObject, Selector, NSString, NSURL?, NSURL) -> Void
            unsafeBitCast(webView.method(for: alternate), to: Load.self)(webView, alternate, html(kind, url: url) as NSString, cardURL as NSURL, url as NSURL)
        } else {
            // Without it, the page stays blank; Reload loads it again (see Browser.reload).
            (webView as? PageView)?.showingError = false
        }
    }

    static func title(_ kind: Kind) -> String {
        switch kind {
        case .crashed: return "This Page Stopped Working"
        case .failed(let error):
            let error = error as NSError
            guard error.domain == NSURLErrorDomain else { return "Can’t Open This Page" }
            switch error.code {
            case NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff:
                return "You’re Not Connected to the Internet"
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
                return "Can’t Find This Site"
            case NSURLErrorCannotConnectToHost, NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost:
                return "Can’t Reach This Site"
            case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateUntrusted,
                 NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid,
                 NSURLErrorClientCertificateRejected, NSURLErrorClientCertificateRequired:
                return "This Connection Isn’t Secure"
            default:
                return "Can’t Open This Page"
            }
        }
    }

    static func message(_ kind: Kind, host: String) -> String {
        switch kind {
        case .crashed: return "Something went wrong with \(host), and it closed several times."
        case .failed(let error):
            let error = error as NSError
            guard error.domain == NSURLErrorDomain else { return error.localizedDescription }
            switch error.code {
            case NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff:
                return "Check your Wi‑Fi or network connection, then try again."
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
                return "Hop can’t find the server at \(host). Check the address for typos."
            case NSURLErrorCannotConnectToHost, NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost:
                return "\(host) didn’t answer. It may be down or busy."
            case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateUntrusted,
                 NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid,
                 NSURLErrorClientCertificateRejected, NSURLErrorClientCertificateRequired:
                return "Hop can’t make a secure connection to \(host), so it didn’t open the page."
            default:
                return error.localizedDescription
            }
        }
    }

    #if DEBUG
    static func htmlForTests(_ kind: Kind, url: URL) -> String { html(kind, url: url) }
    #endif

    private static func html(_ kind: Kind, url: URL) -> String {
        let host = url.host() ?? URLInput.display(url, hostOnly: true)
        let title = escape(title(kind)), message = escape(message(kind, host: host))
        let address = escape(url.absoluteString)
        return """
            <!doctype html><html><head><meta charset="utf-8"><meta name="color-scheme" content="light dark">
            <title>\(title)</title>
            <style>
              body { font: 14px -apple-system, sans-serif; margin: 0; min-height: 100vh; display: flex;
                     align-items: center; justify-content: center; background: Canvas; color: CanvasText; }
              main { max-width: 460px; padding: 32px; text-align: center; }
              h1 { font-size: 22px; font-weight: 600; margin: 0 0 10px; }
              p { color: GrayText; line-height: 1.45; margin: 0; }
              #a { font-size: 12px; margin-top: 10px; word-break: break-all; }
              button { margin-top: 20px; font: inherit; font-size: 13px; padding: 6px 18px; border-radius: 7px;
                       border: 1px solid rgba(128, 128, 128, 0.45); background: ButtonFace; color: ButtonText; }
            </style></head>
            <body><main>
              <h1>\(title)</h1>
              <p>\(message)</p>
              <p id="a">\(address)</p>
              <button id="retry" onclick="location.replace(\(json(url.absoluteString)))">Try Again</button>
            </main></body></html>
            """
    }

    /// A string for a script, quoted; then made safe inside an attribute.
    private static func json(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [text])) ?? Data("[\"\"]".utf8)
        let array = String(decoding: data, as: UTF8.self)
        return escape(String(array.dropFirst().dropLast()))
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}
