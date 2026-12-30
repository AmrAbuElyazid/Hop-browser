// Adapted in part from Search (https://github.com/driceroland/Search),
// FullScreenReturn.swift, FullScreenTitle.swift and VideoKeys.swift.
// Copyright (c) 2026 Office Commun. MIT License; see THIRD_PARTY_NOTICES.md.

import AppKit
import WebKit

/// Resolves which `Browser` (and specific fullscreen `BrowserTab`) owns a
/// window — either directly or through an element in HTML5 fullscreen inside
/// WebKit's private fullscreen window.
enum FullScreenControl {
    struct Owner {
        let browser: Browser
        let fullscreenTab: BrowserTab?
        let fullscreenPage: WKWebView?
    }

    static func owning(window: NSWindow?) -> Owner? {
        guard let window else { return nil }
        let browsers = Browser.all.allObjects
        if let direct = browsers.first(where: { $0.window === window }) {
            return Owner(browser: direct, fullscreenTab: nil, fullscreenPage: nil)
        }
        for browser in browsers {
            for tab in browser.allPages {
                guard let page = tab.webView, page.window === window,
                      page.fullscreenState != .notInFullscreen else { continue }
                return Owner(browser: browser, fullscreenTab: tab, fullscreenPage: page)
            }
        }
        return nil
    }

    /// Leaves HTML5 fullscreen cleanly via WebKit's `closeAllMediaPresentations`
    /// while suppressing `FullScreenReturn` so the subsequent window activation
    /// never bounces back into fullscreen. Runs `then` once WebKit completes
    /// (with a safety timeout so shortcuts never hang).
    static func exitFullscreen(in page: WKWebView, then: @escaping @MainActor () -> Void = {}) {
        FullScreenReturn.suppress(for: 2.0)
        guard page.fullscreenState != .notInFullscreen else {
            then()
            return
        }
        var finished = false
        let finish: @MainActor () -> Void = {
            guard !finished else { return }
            finished = true
            then()
        }
        page.closeAllMediaPresentations {
            MainActor.assumeIsolated { finish() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            MainActor.assumeIsolated { finish() }
        }
    }
}

/// Returns the user to WebKit's HTML5 fullscreen Space when switching back to
/// Hop via ⌘Tab / Dock activation or re-selecting the active fullscreen tab,
/// without blocking intentional visits to the main window via Mission Control,
/// Space swipes, `⌘\``, or closing Settings.
enum FullScreenReturn {
    private static weak var left: NSWindow?
    private static var watches: [NSObjectProtocol] = []
    private static var suppressUntil: TimeInterval = -.infinity

    static func start() {
        guard watches.isEmpty else { return }
        let center = NotificationCenter.default
        watches = [
            center.addObserver(forName: NSApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { leaving(key: NSApp.keyWindow) }
            },
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { back() } }
            },
        ]
    }

    /// Temporarily suppresses auto-return while a shortcut or PiP flow is
    /// deliberately leaving HTML5 fullscreen.
    static func suppress(for seconds: TimeInterval, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        left = nil
        suppressUntil = max(suppressUntil, now + seconds)
    }

    #if DEBUG
    static func resetSuppression() {
        suppressUntil = -.infinity
    }
    #endif

    static func leaving(key: NSWindow?) {
        left = key.flatMap { holdsFullScreenPage($0) ? $0 : nil }
    }

    static func back(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        defer { left = nil }
        guard !Store.isScratch,
              let window = returning(left: left, key: NSApp.keyWindow,
                                     clicked: NSEvent.pressedMouseButtons != 0,
                                     now: now, fills: holdsFullScreenPage) else { return }
        window.makeKeyAndOrderFront(nil)
    }

    /// Re-selecting an already-active tab whose page is in WebKit's fullscreen
    /// window brings that fullscreen window key and front.
    @discardableResult
    static func front(_ tab: BrowserTab, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard let window = returning(left: tab.webView?.window, key: NSApp.keyWindow,
                                     clicked: false, now: now, fills: holdsFullScreenPage) else { return false }
        if !Store.isScratch { window.makeKeyAndOrderFront(nil) }
        return true
    }

    static func returning(left: NSWindow?, key: NSWindow?, clicked: Bool,
                          now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                          fills: (NSWindow) -> Bool) -> NSWindow? {
        guard now >= suppressUntil, !clicked, let left, left !== key, left.isVisible, fills(left) else { return nil }
        return left
    }

    static func holdsFullScreenPage(_ window: NSWindow) -> Bool {
        Browser.all.allObjects.contains { browser in
            window !== browser.window && browser.allPages.contains { tab in
                guard let page = tab.webView else { return false }
                return page.window === window && page.fullscreenState == .inFullscreen
            }
        }
    }
}

/// Gives WebKit's untitled HTML5 fullscreen window the page's title so
/// screen-share pickers (Discord, Zoom, Meet) list it clearly.
enum FullScreenTitle {
    static func follow(_ page: WKWebView) {
        guard page.fullscreenState == .inFullscreen, let window = page.window,
              !Browser.all.allObjects.contains(where: { $0.window === window }) else { return }
        let title = page.title.flatMap { $0.isEmpty ? nil : $0 }
            ?? page.url.map { URLInput.display($0, hostOnly: true) }
            ?? "Hop"
        if window.title != title { window.title = title }
        window.isExcludedFromWindowsMenu = true
    }
}

/// Space (play/pause) and ← / → (±5 s) on focused native `<video controls>` /
/// `<audio controls>` inline, matching Chrome and Firefox. Runs strictly in
/// Hop's isolated `.defaultClient` world; custom players (YouTube, Vimeo) that
/// handle their own keys or hide native controls are left untouched.
enum VideoKeys {
    static let script = WKUserScript(source: #"""
        (() => {
          if (window.__hopVideoKeys) return;
          window.__hopVideoKeys = true;
          window.addEventListener('keydown', (e) => {
            if (e.defaultPrevented || e.metaKey || e.ctrlKey || e.altKey || e.shiftKey) return;
            const media = e.target;
            if (!(media instanceof HTMLMediaElement) || !media.controls) return;
            // In fullscreen, WebKit's native controls handle Space themselves.
            if (document.fullscreenElement || media.webkitDisplayingFullscreen) return;
            if (e.key === ' ') {
              if (media.paused || media.ended) media.play().catch(() => {}); else media.pause();
            } else if ((e.key === 'ArrowLeft' || e.key === 'ArrowRight') && isFinite(media.duration)) {
              const next = media.currentTime + (e.key === 'ArrowRight' ? 5 : -5);
              media.currentTime = Math.max(0, Math.min(media.duration, next));
            } else {
              return;
            }
            e.preventDefault();
          });
        })();
        """#, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient)
}
