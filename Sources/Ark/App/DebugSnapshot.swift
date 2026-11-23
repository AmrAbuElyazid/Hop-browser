#if DEBUG
import AppKit
import WebKit

/// Debug builds only, for checking the interface without screen-recording
/// permission: launched with ARK_SNAPSHOT=/path/shot.png, Ark draws its own
/// window to that file after ARK_SNAPSHOT_DELAY seconds (default 3).
/// ARK_SNAPSHOT_SHOW=commandbar|find opens that overlay first.
/// Nothing listens and nothing outside the launch can trigger it; release
/// builds don't contain it.
enum DebugSnapshot {
    static func scheduleIfAsked() {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["ARK_SNAPSHOT"] else { return }
        let delay = Double(environment["ARK_SNAPSHOT_DELAY"] ?? "") ?? 3
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay - 1.5)) {
            NSLog("Ark snapshot: show=%@ browser=%@", environment["ARK_SNAPSHOT_SHOW"] ?? "-", Browser.debugShared == nil ? "missing" : "ok")
            guard let browser = Browser.debugShared else { return }
            switch environment["ARK_SNAPSHOT_SHOW"] {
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
        func shown(_ window: NSWindow) -> Bool { window.isVisible && window.contentView != nil && window.level == .normal }
        guard let window = NSApp.keyWindow.flatMap({ shown($0) ? $0 : nil }) ?? NSApp.windows.first(where: shown),
              let frameView = window.contentView?.superview
        else { NSLog("Ark snapshot: no window"); return }

        // Web pages draw in another process, which caching the window can't
        // see. Each visible page is pictured and its picture laid over it, in
        // place, so overlays above the page still come out on top.
        var standIns: [NSView] = []
        for webView in webViews(in: frameView) where !webView.isHiddenOrHasHiddenAncestor {
            guard let image = try? await webView.takeSnapshot(configuration: nil) else { continue }
            let standIn = NSImageView(frame: webView.frame)
            standIn.image = image
            standIn.imageScaling = .scaleAxesIndependently
            standIn.autoresizingMask = [.width, .height]
            webView.superview?.addSubview(standIn, positioned: .above, relativeTo: webView)
            standIns.append(standIn)
        }
        defer { standIns.forEach { $0.removeFromSuperview() } }

        guard let picture = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return }
        frameView.cacheDisplay(in: frameView.bounds, to: picture)
        do {
            try picture.representation(using: .png, properties: [:])?.write(to: url)
            NSLog("Ark snapshot: wrote %@", url.path)
        } catch {
            NSLog("Ark snapshot: %@", error.localizedDescription)
        }
    }

    private static func webViews(in view: NSView) -> [WKWebView] {
        if let webView = view as? WKWebView { return [webView] }
        return view.subviews.flatMap(webViews(in:))
    }
}
#endif
