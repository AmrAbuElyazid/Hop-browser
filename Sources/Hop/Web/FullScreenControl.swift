// Adapted in part from Search (https://github.com/driceroland/Search),
// FullScreenReturn.swift, FullScreenTitle.swift and VideoKeys.swift.
// Copyright (c) 2026 Office Commun. MIT License; see THIRD_PARTY_NOTICES.md.

import AppKit
import WebKit

/// Resolves which `Browser` owns a window — either directly or through an
/// element in HTML5 fullscreen inside WebKit's private fullscreen window.
enum FullScreenControl {
    static func owning(window: NSWindow?) -> (browser: Browser, fullscreenPage: WKWebView?)? {
        guard let window else { return nil }
        let browsers = Browser.all.allObjects
        if let direct = browsers.first(where: { $0.window === window }) {
            return (direct, nil)
        }
        for browser in browsers {
            for tab in browser.allPages {
                guard let page = tab.webView, page.window === window,
                      page.fullscreenState != .notInFullscreen else { continue }
                return (browser, page)
            }
        }
        return nil
    }

    /// Asks the page to leave HTML5 fullscreen cleanly via DOM APIs.
    static func exitFullscreen(in page: WKWebView) {
        page.evaluateJavaScript("""
            (function () {
              if (document.fullscreenElement && typeof document.exitFullscreen === 'function') {
                try { document.exitFullscreen().catch(function () {}); } catch (e) {}
              } else if (document.webkitFullscreenElement && typeof document.webkitExitFullscreen === 'function') {
                try { document.webkitExitFullscreen(); } catch (e) {}
              }
            })();
            """, in: nil, in: .defaultClient) { _ in }
    }
}

/// Returns the user to WebKit's HTML5 fullscreen Space when switching back to
/// Hop via ⌘Tab, Space swipe, Mission Control, Dock, or re-selecting the tab,
/// instead of stranding them on WebKit's blurred placeholder window.
enum FullScreenReturn {
    private static weak var left: NSWindow?
    private static var watches: [NSObjectProtocol] = []
    private static var lastBounce: TimeInterval = -.infinity
    static let gap: TimeInterval = 0.3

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
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { note in
                MainActor.assumeIsolated {
                    guard let window = note.object as? NSWindow,
                          Browser.all.allObjects.contains(where: { $0.window === window }) else { return }
                    let clicked = mouseDown(in: window)
                    DispatchQueue.main.async { MainActor.assumeIsolated { landed(on: window, clicked: clicked) } }
                }
            },
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    guard NSApp.isActive, let window = NSApp.keyWindow,
                          Browser.all.allObjects.contains(where: { $0.window === window }) else { return }
                    let clicked = mouseDown(in: window)
                    DispatchQueue.main.async { MainActor.assumeIsolated { landed(on: window, clicked: clicked) } }
                }
            },
        ]
    }

    static func mouseDown(in window: NSWindow) -> Bool {
        guard let event = NSApp.currentEvent,
              [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) else { return false }
        return event.window === window && ProcessInfo.processInfo.systemUptime - event.timestamp < 1
    }

    static func landed(on window: NSWindow, clicked: Bool) {
        guard !Store.isScratch,
              let browser = Browser.all.allObjects.first(where: { $0.window === window }),
              NSApp.keyWindow === window, let tab = browser.selectedTab else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard let full = landing(front: tab.webView?.window, key: window, clicked: clicked,
                                 sinceLast: now - lastBounce, fills: holdsFullScreenPage) else { return }
        lastBounce = now
        full.makeKeyAndOrderFront(nil)
    }

    static func landing(front: NSWindow?, key: NSWindow?, clicked: Bool,
                        sinceLast: TimeInterval, fills: (NSWindow) -> Bool) -> NSWindow? {
        guard sinceLast >= gap else { return nil }
        return returning(left: front, key: key, clicked: clicked, fills: fills)
    }

    static func leaving(key: NSWindow?) {
        left = key.flatMap { holdsFullScreenPage($0) ? $0 : nil }
    }

    static func back() {
        defer { left = nil }
        guard !Store.isScratch,
              let window = returning(left: left, key: NSApp.keyWindow,
                                     clicked: NSEvent.pressedMouseButtons != 0,
                                     fills: holdsFullScreenPage) else { return }
        window.makeKeyAndOrderFront(nil)
    }

    /// Re-selecting an already-active tab whose page is in WebKit's fullscreen
    /// window brings that fullscreen window key and front.
    @discardableResult
    static func front(_ tab: BrowserTab) -> Bool {
        guard let window = returning(left: tab.webView?.window, key: NSApp.keyWindow,
                                     clicked: false, fills: holdsFullScreenPage) else { return false }
        if !Store.isScratch { window.makeKeyAndOrderFront(nil) }
        return true
    }

    static func returning(left: NSWindow?, key: NSWindow?, clicked: Bool,
                          fills: (NSWindow) -> Bool) -> NSWindow? {
        guard !clicked, let left, left !== key, left.isVisible, fills(left) else { return nil }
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
