import AppKit
import WebKit

/// When pages end. A page let go by its tab (closed, asleep, archived, its
/// window closed) is closed for good, so nothing it was playing goes on.
///
/// Letting go of a page's view used to be all: WebKit closes a page when its
/// view goes, but something could keep the view (a private window's last
/// tab did), and its sound played on with no tab to stop it. So a page is
/// closed as its tab lets go, and any page no tab holds is closed too: after
/// a tab or window goes, and every so often.
enum PageLife {
    /// The pages some tab holds, in any window, private ones included.
    static var held: Set<ObjectIdentifier> {
        let browsers = Browser.all.allObjects
        // A tab dragged out of a window is on its way to a new one.
        let moving = browsers.flatMap { $0.library.opening.values.compactMap(\.tab) }
        return Set((browsers.flatMap(\.allPages) + moving).compactMap(\.webView).map(ObjectIdentifier.init))
    }

    /// Pages still open that no tab holds.
    static var stray: [PageView] {
        let held = held
        return PageView.all.allObjects.filter { !$0.isClosed && !held.contains(ObjectIdentifier($0)) }
    }

    /// Closes every page no tab holds.
    static func sweep() {
        for page in stray {
            page.removeFromSuperview()
            page.closePage()
        }
    }

    /// A sweep once whatever is under way has settled (a tab's page moving
    /// to another tab happens all at once, but a window closing takes a
    /// moment to let its browser go).
    static func sweepSoon() {
        sweeping?.cancel()
        sweeping = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            sweep()
        }
    }

    private static var sweeping: Task<Void, Never>?
    private static var clock: Timer?

    /// Starts the sweeps: as windows close, and every half minute.
    static func start() {
        guard clock == nil else { return }
        clock = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            MainActor.assumeIsolated { sweep() }
        }
        clock?.tolerance = 5
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let window = note.object as? NSWindow else { return }
                for browser in Browser.all.allObjects where browser.window === window { browser.windowWillClose() }
                sweepSoon()
            }
        }
    }
}

/// Something typed into a page and not sent yet (a comment, a message, a
/// form half filled in): a tab with one isn't put to sleep or archived,
/// which would lose it. Pages keep no record of what's typed into them
/// across a reload, so Hop notices it, in its own world.
enum Drafts {
    static let script = WKUserScript(source: """
        (() => {
          const typed = new Set(), seen = new WeakSet();
          let toldFrame = false;
          // A search or filter box keeps its query on many sites; that's no draft.
          const search = (el) => el.getAttribute('type') === 'search' || /^(searchbox|combobox)$/.test(el.getAttribute('role') || '')
            || (el.closest && el.closest('[role=search]')) || /^(q|query|search|s)$/i.test(el.name || el.id || '');
          const editable = (el) => el && !search(el) && (el.isContentEditable || el.tagName === 'TEXTAREA'
            || (el.tagName === 'INPUT' && /^(text|email|url|tel|number)?$/i.test(el.getAttribute('type') || '')));
          document.addEventListener('input', (event) => {
            const el = event.composedPath ? event.composedPath()[0] : event.target;
            // Typed by you, once per field.
            if (!event.isTrusted || !editable(el) || seen.has(el)) return;
            seen.add(el);
            typed.add(new WeakRef(el));
            if (!toldFrame && window.top !== window) {
              toldFrame = true;
              const h = window.webkit && webkit.messageHandlers && webkit.messageHandlers.hopMedia;
              if (h) h.postMessage('frame-draft');
            }
          }, true);
          // Sent: a one-line field's text is done with.
          const done = (el) => { for (const ref of typed) { const t = ref.deref(); if (!t || t === el || (el.contains && el.contains(t))) { typed.delete(ref); if (t) seen.delete(t); } } };
          document.addEventListener('submit', (event) => done(event.target), true);
          document.addEventListener('keydown', (event) => {
            const el = event.composedPath ? event.composedPath()[0] : event.target;
            if (event.key === 'Enter' && el && el.tagName === 'INPUT') done(el);
          }, true);
          // Typed into, still on the page, and not emptied (sent, cleared).
          window.__hopHasDraft = () => {
            for (const ref of typed) {
              const el = ref.deref();
              if (!el || !el.isConnected) { typed.delete(ref); if (el) seen.delete(el); continue; }
              const text = el.isContentEditable ? el.textContent : el.value;
              if (text && text.trim()) return true;
            }
            return false;
          };
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient)

    static func hasDraft(in webView: WKWebView, frames: [WKFrameInfo] = []) async -> Bool {
        let main = (try? await webView.evaluateJavaScript("window.__hopHasDraft ? window.__hopHasDraft() : false",
                                                          in: nil, contentWorld: .defaultClient)) as? Bool ?? false
        if main { return true }
        for frame in frames {
            let sub = (try? await webView.evaluateJavaScript("window.__hopHasDraft ? window.__hopHasDraft() : false",
                                                             in: frame, contentWorld: .defaultClient)) as? Bool ?? false
            if sub { return true }
        }
        return false
    }
}

extension Browser {
    /// The browser whose tab holds a page, whichever window it's in now.
    static func owning(_ webView: WKWebView) -> Browser? {
        all.allObjects.first { browser in browser.allPages.contains { $0.webView === webView } }
    }
}

extension WKWebView {
    /// Closes the page for good: what it plays stops (a floating video's
    /// window and full screen go with it), loading stops, and WebKit lets the
    /// page go even if something still holds this view. Its tab has let go.
    func closePage() {
        if let page = self as? PageView {
            guard !page.isClosed else { return }
            page.isClosed = true
            page.clearPendingWindowWork()
            page.cancelTransientZoom()
        }
        Stuck.watch(self)
        closeAllMediaPresentations {}
        pauseAllMediaPlayback {}
        setAllMediaPlaybackSuspended(true) {}
        stopLoading()
        // WebKit's own way to end a page now, which Safari uses for a tab
        // closing, rather than when the last hold on its view goes.
        let close = NSSelectorFromString("_close")
        if responds(to: close) { perform(close) }
    }

    /// Whether the page can go at once. If not, WebKit asks it: it closes
    /// through `webViewDidClose` unless you choose to stay ("Leave this
    /// page?"). Most pages have nothing to say and go at once. Outside
    /// WebKit's public interface, so asked for before use.
    func closesAtOnce() -> Bool {
        guard responds(to: NSSelectorFromString("_tryClose")) else { return true }
        return (value(forKey: "_tryClose") as? Bool) ?? true
    }

    /// Whether the page is playing sound (WebKit's own count, which the
    /// speaker in Safari's tabs shows). Outside WebKit's public interface,
    /// so asked for before use.
    var isPlayingAudio: Bool {
        guard responds(to: NSSelectorFromString("_isPlayingAudio")) else { return false }
        return (value(forKey: "_isPlayingAudio") as? Bool) ?? false
    }
}
