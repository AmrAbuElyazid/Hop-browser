import AppKit
import WebKit

/// PDFs open in WebKit's own viewer, Safari's: pages drawn sharp at any
/// zoom, ⌘F, text selection, and a floating bar (zoom, Open in Preview,
/// download). What it needs from Hop goes through WebKit methods outside its
/// public interface, each asked for before use: a WebKit without one just
/// goes without.
enum PDFPages {
    /// Whether the page in the main frame is a PDF.
    static func isShowingPDF(_ webView: WKWebView) -> Bool {
        guard webView.responds(to: NSSelectorFromString("_isDisplayingPDF")) else { return false }
        return (webView.value(forKey: "_isDisplayingPDF") as? Bool) ?? false
    }

    /// A PDF's file name: what its response suggests (the server's name for
    /// it, else the address's last part), ending in .pdf, as WebKit names it
    /// when it's downloaded.
    static func fileName(_ suggested: String?, url: URL?) -> String {
        var name = suggested.map(DownloadDelegate.safeName) ?? ""
        if name.isEmpty || name == "download" {
            name = url.map { $0.lastPathComponent.removingPercentEncoding ?? $0.lastPathComponent } ?? ""
            name = DownloadDelegate.safeName(name == "/" ? "" : name)
        }
        if !name.lowercased().hasSuffix(".pdf") { name += ".pdf" }
        return name
    }

    /// The page's file: for a PDF, the PDF that arrived, with whatever's
    /// been typed into its form. Only whole once it has finished loading.
    static func originalData(of webView: WKWebView) async -> Data? {
        let selector = NSSelectorFromString("_getMainResourceDataWithCompletionHandler:")
        guard webView.responds(to: selector) else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector, @escaping @convention(block) (NSData?, NSError?) -> Void) -> Void
        let get = unsafeBitCast(webView.method(for: selector), to: Getter.self)
        return await withCheckedContinuation { continuation in
            get(webView, selector) { data, _ in continuation.resume(returning: data as Data?) }
        }
    }

    /// Brings up WebKit's bar on a PDF. On its own it shows for a few
    /// seconds when the PDF opens, then only when the pointer comes close to
    /// it; Hop shows it whenever the pointer moves over the PDF, and WebKit
    /// hides it again a few seconds after the pointer stops.
    static func showBar(on webView: WKWebView) {
        guard webView.responds(to: NSSelectorFromString("_pdfHUDs")),
              let bars = webView.value(forKey: "_pdfHUDs") as? NSSet else { return }
        let show = NSSelectorFromString("show")
        for case let bar as NSView in bars where bar.responds(to: show) {
            bar.perform(show)
        }
    }

    #if DEBUG
    /// Whether WebKit's bar is up, for UI scripts: "shown", "hidden" or "none".
    static func barState(of webView: WKWebView) -> String {
        guard let bars = webView.value(forKey: "_pdfHUDs") as? NSSet, let hud = bars.anyObject() as? NSView,
              let bar = hud.subviews.first else { return "none" }
        // WebKit's view covers the PDF; the bar in it fades out, then hides.
        return !bar.isHidden && bar.alphaValue > 0.05 ? "shown" : "hidden"
    }
    #endif
}
