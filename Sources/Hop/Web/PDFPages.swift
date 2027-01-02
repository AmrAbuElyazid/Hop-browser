import AppKit
import HopAgent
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
        var name = suggested ?? ""
        if DownloadDelegate.safeName(name) == "download" {
            name = url.map { $0.lastPathComponent.removingPercentEncoding ?? $0.lastPathComponent } ?? ""
        }
        return DownloadDelegate.safeName(name, endingIn: "pdf")
    }

    /// The page's file: for a PDF, the PDF that arrived, with whatever's
    /// been typed into its form. Only whole once it has finished loading.
    static func originalData(of webView: WKWebView) async -> Data? {
        await webView.mainResourceData()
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
        // From macOS 27.3 it's SwiftUI, and what fades is the one view in it.
        let fading = bar.subviews.count == 1 ? [bar, bar.subviews[0]] : [bar]
        return fading.allSatisfy { !$0.isHidden && $0.alphaValue > 0.05 } ? "shown" : "hidden"
    }
    #endif
}
