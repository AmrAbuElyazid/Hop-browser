#if DEBUG
import AppKit
import ScreenCaptureKit
import WebKit

/// Debug builds only, for checking the interface without screen-recording
/// permission: launched with HOP_SNAPSHOT=/path/shot.png, Hop draws its own
/// window to that file after HOP_SNAPSHOT_DELAY seconds (default 3).
/// HOP_SNAPSHOT_SHOW=commandbar|find opens that overlay first.
/// Nothing listens and nothing outside the launch can trigger it; release
/// builds don't contain it.
enum DebugSnapshot {
    static func scheduleIfAsked() {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["HOP_SNAPSHOT"] else { return }
        let delay = Double(environment["HOP_SNAPSHOT_DELAY"] ?? "") ?? 3
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay - 1.5)) {
            NSLog("Hop snapshot: show=%@ browser=%@", environment["HOP_SNAPSHOT_SHOW"] ?? "-", Browser.debugShared == nil ? "missing" : "ok")
            guard let browser = Browser.debugShared else { return }
            switch environment["HOP_SNAPSHOT_SHOW"] {
            case "commandbar": browser.showCommandBar(.newTab)
            case "find":
                browser.findQuery = "domain"
                browser.showFind()
                browser.find(backwards: false)
            default: break
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            Task { await capture(to: URL(fileURLWithPath: path)) }
        }
    }

    static func capture(to url: URL) async {
        // The window in front (Settings, say), or else the first one.
        func shown(_ window: NSWindow) -> Bool { window.isVisible && window.contentView != nil && [.normal, .floating].contains(window.level) }
        guard let window = NSApp.keyWindow.flatMap({ shown($0) ? $0 : nil }) ?? NSApp.windows.first(where: shown),
              let frameView = window.contentView?.superview
        else { NSLog("Hop snapshot: no window"); return }

        // Web pages draw in another process, which caching the window can't
        // see. Each visible page is pictured and its picture laid over it, in
        // place, so overlays above the page still come out on top.
        var standIns: [NSView] = []
        for webView in webViews(in: frameView) where !webView.isHiddenOrHasHiddenAncestor {
            guard let image = try? await webView.takeSnapshot(configuration: nil) else { continue }
            let standIn = NSImageView(frame: webView.bounds)
            standIn.image = image
            standIn.imageScaling = .scaleAxesIndependently
            standIn.autoresizingMask = [.width, .height]
            // Over the page's content, under WebKit's own controls on it (a PDF's bar).
            if let content = webView.subviews.first {
                webView.addSubview(standIn, positioned: .above, relativeTo: content)
            } else {
                standIn.frame = webView.frame
                webView.superview?.addSubview(standIn, positioned: .above, relativeTo: webView)
            }
            standIns.append(standIn)
        }
        defer { standIns.forEach { $0.removeFromSuperview() } }

        guard let picture = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return }
        frameView.cacheDisplay(in: frameView.bounds, to: picture)
        do {
            try picture.representation(using: .png, properties: [:])?.write(to: url, options: .atomic)
            NSLog("Hop snapshot: wrote %@", url.path)
        } catch {
            NSLog("Hop snapshot: %@", error.localizedDescription)
        }
    }

    /// The window as it is on screen, pixel for pixel: what the window
    /// server shows, pages and WebKit's own controls included, at the
    /// screen's resolution. An app may picture its own windows without
    /// Screen Recording permission. The window must be on screen.
    /// panel: the panel in front instead (⌘Q's), on its own.
    static func captureScreen(to url: URL, panel: Bool = false) async throws {
        func shown(_ window: NSWindow) -> Bool { window.isVisible && window.contentView != nil && [.normal, .floating].contains(window.level) }
        let found = panel ? NSApp.windows.first { $0 is NSPanel && $0.isVisible && $0.alphaValue > 0 }
            : NSApp.keyWindow.flatMap({ shown($0) ? $0 : nil }) ?? NSApp.windows.first(where: shown)
        // A sheet is pictured with the window it's over, so the picture is that window's size.
        guard let window = found?.sheetParent ?? found else {
            throw CaptureFailure(panel ? "no panel" : "no window")
        }
        let content = try await SCShareableContent.currentProcess
        guard let mine = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
            throw CaptureFailure("window not shareable")
        }
        let filter = SCContentFilter(desktopIndependentWindow: mine)
        let configuration = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        configuration.width = Int(filter.contentRect.width * scale)
        configuration.height = Int(filter.contentRect.height * scale)
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw CaptureFailure("no PNG")
        }
        try data.write(to: url, options: .atomic)
    }

    struct CaptureFailure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private static func webViews(in view: NSView) -> [WKWebView] {
        if let webView = view as? WKWebView { return [webView] }
        return view.subviews.flatMap(webViews(in:))
    }
}
#endif
