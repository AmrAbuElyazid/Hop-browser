import WebKit

/// Cast… / AirPlay: opens WebKit's native AirPlay playback target picker for the
/// page's best castable `<video>` element (preferring one currently playing, then
/// the largest visible). Runs strictly in Hop's isolated `.defaultClient` world.
///
/// When the page has no castable `<video>` (or the page disables remote playback),
/// `Browser.cast` falls back to a Screen Mirroring sheet pointing to Control Center
/// and Displays Settings.
enum PageCast {
    #if DEBUG
    /// When true, `run(in:)` reports `"would-pick:<id>"` instead of opening WebKit's picker.
    static var dryRun = false
    #endif

    /// Selects the best castable `<video>` in the main frame and triggers its AirPlay picker.
    /// Returns `"picker"`, `"none"`, `"blocked"`, or (in DEBUG dry-run mode) `"would-pick:<id>"`.
    static func script(dryRun: Bool) -> String {
        """
        (function () {
          var dryRun = \(dryRun ? "true" : "false");
          var videos = document.querySelectorAll('video');
          var best = null, bestPlaying = false, bestArea = -1;
          var sawBlocked = false;
          for (var i = 0; i < videos.length; i++) {
            var v = videos[i];
            if (v.srcObject) continue;
            var hasSource = !!(v.currentSrc || v.getAttribute('src') || v.querySelector('source[src]'));
            if (!hasSource) continue;
            var airplay = (v.getAttribute('x-webkit-airplay') || '').toLowerCase();
            if (v.disableRemotePlayback || airplay === 'deny') {
              sawBlocked = true;
              continue;
            }
            var box = v.getBoundingClientRect();
            var style = getComputedStyle(v);
            var visible = box.width > 0 && box.height > 0 && style.visibility !== 'hidden' && style.display !== 'none';
            var area = visible ? box.width * box.height : 0;
            var playing = !v.paused && !v.ended && v.readyState >= 2;
            if (!best || (playing && !bestPlaying) || (playing === bestPlaying && area > bestArea)) {
              best = v;
              bestPlaying = playing;
              bestArea = area;
            }
          }
          if (!best) return sawBlocked ? 'blocked' : 'none';
          if (dryRun) return 'would-pick:' + (best.id || '');
          if (typeof best.webkitShowPlaybackTargetPicker === 'function') {
            try { best.webkitShowPlaybackTargetPicker(); return 'picker'; } catch (e) {}
          }
          if (best.remote && typeof best.remote.prompt === 'function') {
            try {
              var p = best.remote.prompt();
              if (p && typeof p.catch === 'function') p.catch(function () {});
              return 'picker';
            } catch (e) {}
          }
          return 'none';
        })();
        """
    }

    static func run(in webView: WKWebView) async -> String {
        let dry: Bool
        #if DEBUG
        dry = dryRun
        #else
        dry = false
        #endif
        return (try? await webView.evaluateJavaScript(script(dryRun: dry), in: nil, contentWorld: .defaultClient)) as? String ?? "none"
    }
}
