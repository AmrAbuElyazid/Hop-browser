// Adapted from Search (https://github.com/driceroland/Search), NativePiP.swift.
// Copyright (c) 2026 Office Commun. MIT License; see THIRD_PARTY_NOTICES.md.

import AppKit
import WebKit

/// A page's video in macOS's own picture in picture: the window Safari
/// uses, floating over everything. ⇧⌘P by hand, and, as in Arc, by itself
/// when you leave a tab whose video is playing with sound.
///
/// WebKit wants a user gesture to go into picture in picture; a script Hop
/// runs in a page counts as one. The scripts run in Hop's own world (the
/// video element is the same there), never the page's.
///
/// A page whose video floats stays in the window, out of sight (see
/// PaneStage.mountedTabs), from the moment it might float: WebKit puts the
/// video back into the page it came from, and the window's buttons (play,
/// back to the tab, close) work only while that page is in a window. It
/// isn't put to sleep while its video floats either.
enum FloatingVideo {
    /// WebKit lets pages into picture in picture on the Mac only with a
    /// preference outside its public interface, off by default (Safari turns
    /// it on). Asked for before use; without it, videos just don't float.
    static func allow(_ preferences: WKPreferences) {
        let set = NSSelectorFromString("_setAllowsPictureInPictureMediaPlayback:")
        guard preferences.responds(to: set) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(preferences.method(for: set), to: Setter.self)(preferences, set, true)
    }

    /// Whether a page's video is in picture in picture right now, as WebKit
    /// knows it; nil if this WebKit can't say.
    static func isActive(in webView: WKWebView) -> Bool? {
        let get = NSSelectorFromString("_isPictureInPictureActive")
        guard webView.responds(to: get) else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(webView.method(for: get), to: Getter.self)(webView, get)
    }

    /// WebKit's own picture in picture switch, for the video its media
    /// controls are for, wherever it is (a frame, a player's shadow root):
    /// what the scripts can't reach. Answers whether it could.
    static func toggle(in webView: WKWebView) -> Bool {
        let can = NSSelectorFromString("_canTogglePictureInPicture")
        let toggle = NSSelectorFromString("_togglePictureInPicture")
        guard webView.responds(to: can), webView.responds(to: toggle) else { return false }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
        typealias Action = @convention(c) (AnyObject, Selector) -> Void
        guard unsafeBitCast(webView.method(for: can), to: Getter.self)(webView, can) else { return false }
        unsafeBitCast(webView.method(for: toggle), to: Action.self)(webView, toggle)
        return true
    }

    /// The video to float, and floats it. `byHand` (⇧⌘P): one already
    /// floating comes back instead, and any video can go, playing ones
    /// first. By itself, only one you'd miss: playing with sound, of some
    /// size (scrolled out of view is fine: the comments under a video), not
    /// a short clip, never a muted preview, ad or background loop. The one
    /// most on screen wins, then the biggest. Answers "in", "out", "none" or "refused" (or, as
    /// a dry run for tests, "would-pick:" and the video's id).
    static func float(byHand: Bool, dryRun: Bool = false) -> String {
        """
        (function () {
          var byHand = \(byHand ? "true" : "false"), dryRun = \(dryRun ? "true" : "false");
          var videos = Array.prototype.slice.call(document.querySelectorAll('video'));
          for (var i = 0; i < videos.length; i++) {
            if (videos[i].webkitPresentationMode === 'picture-in-picture') {
              if (!byHand) return 'in';
              try { videos[i].webkitSetPresentationMode('inline'); return 'out'; } catch (e) { return 'refused'; }
            }
          }
          var vw = window.innerWidth || document.documentElement.clientWidth;
          var vh = window.innerHeight || document.documentElement.clientHeight;
          function shown(v) {
            var r = v.getBoundingClientRect();
            var w = Math.max(0, Math.min(r.right, vw) - Math.max(r.left, 0));
            var h = Math.max(0, Math.min(r.bottom, vh) - Math.max(r.top, 0));
            return w * h;
          }
          function size(v) { var r = v.getBoundingClientRect(); return r.width * r.height; }
          function audible(v) { return !v.muted && v.volume > 0; }
          function playing(v) { return !v.paused && !v.ended && v.readyState >= 2; }
          function better(a, b) {
            for (var k = 0; k < a.length; k++) { if (a[k] !== b[k]) return a[k] > b[k]; }
            return false;
          }
          var best = null, bestScore = null;
          for (var j = 0; j < videos.length; j++) {
            var v = videos[j];
            if (v.ended || v.readyState < 1) continue;
            var area = shown(v);
            if (!byHand) {
              if (!playing(v) || !audible(v) || v.disablePictureInPicture) continue;
              if (size(v) < 200 * 112) continue;
              if (isFinite(v.duration) && v.duration < 20) continue;
            } else if (area <= 0 && !playing(v)) {
              continue;
            }
            var score = [playing(v) ? 1 : 0, audible(v) ? 1 : 0, area, size(v)];
            if (!best || better(score, bestScore)) { bestScore = score; best = v; }
          }
          if (!best) return 'none';
          if (dryRun) return 'would-pick:' + (best.id || '');
          if (!best.webkitSupportsPresentationMode || !best.webkitSupportsPresentationMode('picture-in-picture')) return 'refused';
          try { best.webkitSetPresentationMode('picture-in-picture'); return 'in'; } catch (e) { return 'refused'; }
        })();
        """
    }

    /// Back into the page, whatever is floating from it.
    static let back = """
        (function () {
          var videos = document.querySelectorAll('video'), out = false;
          for (var i = 0; i < videos.length; i++) {
            if (videos[i].webkitPresentationMode === 'picture-in-picture') {
              try { videos[i].webkitSetPresentationMode('inline'); out = true; } catch (e) {}
            }
          }
          return out ? 'out' : 'none';
        })();
        """

    /// Whether one of the page's videos is in picture in picture.
    static let isFloating = """
        Array.prototype.some.call(document.querySelectorAll('video'), function (v) {
          return v.webkitPresentationMode === 'picture-in-picture';
        });
        """

    static func run(_ script: String, in webView: WKWebView) async -> String {
        (try? await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)) as? String ?? "refused"
    }

    // MARK: - Double-click

    /// The picture in picture window is drawn by macOS's PIPAgent, not in
    /// Hop's own windows, so Hop never gets its clicks. While a video floats
    /// Hop watches for a double-click landing on one, and takes you to the
    /// tab it came from. Watching the mouse elsewhere needs no permission;
    /// where PIPAgent's windows are, and nothing in them, is all Hop reads.
    @MainActor
    final class DoubleClick {
        static let shared = DoubleClick()
        private var monitor: Any?
        /// What a double-click on a picture in picture window does.
        var onDoubleClick: (() -> Void)?

        /// Watches only while something floats.
        func watch(_ on: Bool) {
            if on, monitor == nil {
                monitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { event in
                    guard event.clickCount == 2 else { return }
                    MainActor.assumeIsolated {
                        let point = DoubleClick.topLeft(NSEvent.mouseLocation)
                        guard DoubleClick.pictureInPictureWindows().contains(where: { $0.contains(point) }) else { return }
                        DoubleClick.shared.onDoubleClick?()
                    }
                }
            } else if !on, let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        /// Screen points with the origin at the top left of the main screen,
        /// as the window list gives bounds.
        static func topLeft(_ point: NSPoint) -> CGPoint {
            let height = NSScreen.screens.first?.frame.height ?? 0
            return CGPoint(x: point.x, y: height - point.y)
        }

        /// Where the picture in picture windows are on screen.
        static func pictureInPictureWindows() -> [CGRect] {
            let agents = Set(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.PIPAgent").map(\.processIdentifier))
            guard !agents.isEmpty,
                  let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
            else { return [] }
            return list.compactMap { info in
                guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, agents.contains(pid),
                      let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                      let rect = CGRect(dictionaryRepresentation: bounds), rect.width > 40, rect.height > 40
                else { return nil }
                return rect
            }
        }
    }
}
