// Adapted from Search (https://github.com/driceroland/Search), NativePiP.swift.
// Copyright (c) 2026 Office Commun. MIT License; see THIRD_PARTY_NOTICES.md.

import WebKit

/// A page's video in macOS's own picture in picture: the window Safari
/// uses, floating over everything. ⇧⌘P by hand, and, as in Arc, by itself
/// when you leave a tab whose video is playing.
///
/// WebKit wants a user gesture to go into picture in picture; a script Ark
/// runs in a page counts as one. The scripts run in Ark's own world (the
/// video element is the same there), never the page's.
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

    /// The largest playing video into picture in picture. `byHand`: one
    /// already floating comes back instead, and a paused one can go too.
    /// Answers "in", "out", "none" or "refused".
    static func float(byHand: Bool) -> String {
        """
        (function () {
          var byHand = \(byHand ? "true" : "false");
          var videos = document.querySelectorAll('video');
          for (var i = 0; i < videos.length; i++) {
            var v = videos[i];
            if (v.webkitPresentationMode === 'picture-in-picture') {
              if (!byHand) return 'in';
              try { v.webkitSetPresentationMode('inline'); return 'out'; } catch (e) { return 'refused'; }
            }
          }
          var best = null, area = 0;
          for (var j = 0; j < videos.length; j++) {
            var w = videos[j];
            if ((w.paused && !byHand) || w.ended || w.readyState < 2) continue;
            var box = w.getBoundingClientRect();
            if (box.width * box.height >= area) { area = box.width * box.height; best = w; }
          }
          if (!best) return 'none';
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

    static func run(_ script: String, in webView: WKWebView) async -> String {
        (try? await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)) as? String ?? "refused"
    }
}
