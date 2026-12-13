// Adapted from Search (https://github.com/driceroland/Search), NativePiP.swift.
// Copyright (c) 2026 Office Commun. MIT License; see THIRD_PARTY_NOTICES.md.

import AppKit
import WebKit

/// A page's video in Hop's own floating window (FloatWindow): ⇧⌘P by hand,
/// the page's own picture in picture button, and, as in Arc, by itself
/// when you leave a tab whose video is playing with sound.
///
/// macOS's picture in picture window (the one Safari uses) snaps to the
/// screen's corners and is hard to resize, so Hop doesn't use it: the
/// page itself goes into Hop's window, showing only its video. Whatever
/// the video is (protected films included), the page draws it as ever.
///
/// The scripts here run in Hop's own world, never the page's; the video
/// that floats is kept there (`__hopFloat`), out of the page's reach.
enum FloatingVideo {
    static let handlerName = "hopFloat"
    private static let channel = "hop-fv-" + UUID().uuidString.lowercased()
    /// On the video while it floats, so the page's picture in picture
    /// properties (see `pageScript`) can say so.
    static let mark = "data-hop-floating"
    /// On `document.documentElement` when the floating video lives inside a
    /// shadow root, avoiding full-DOM shadow walks on normal pages.
    static let shadowAttr = "data-hop-pip-shadow"
    /// On the video when the page itself called `requestPictureInPicture()`,
    /// so `leavepictureinpicture` only fires paired with `enterpictureinpicture`.
    static let requestedAttr = "data-hop-pip-requested"

    /// What the window needs to know of the video, as the page measures it
    /// (CSS pixels, from the top left of the page's view).
    struct Picture: Equatable {
        /// The part of the view the video's picture fills, without the bars
        /// a video of another shape leaves in its box.
        var crop: CGRect
        /// The page's view, in the same units: how CSS pixels map to points.
        var viewport: CGSize
        var videoSize: CGSize
        var paused: Bool
        var muted: Bool
        /// A player in a frame of its own (a video embedded from another
        /// site): the page can't reach its video, only show it.
        var inFrame = false

        /// Width over height, within reason (a page can make a video any shape).
        var aspect: CGFloat { crop.height > 0 ? min(max(crop.width / crop.height, 0.5), 3.5) : 16 / 9 }

        /// From a script's answer: a JSON array, or anything else for none.
        init?(_ answer: String) {
            guard answer.hasPrefix("["), let data = answer.data(using: .utf8),
                  let n = try? JSONSerialization.jsonObject(with: data) as? [Double], n.count >= 10,
                  n[2] > 1, n[3] > 1, n[8] > 0, n[9] > 0 else { return nil }
            crop = CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
            videoSize = CGSize(width: n[4], height: n[5])
            paused = n[6] != 0
            muted = n[7] != 0
            viewport = CGSize(width: n[8], height: n[9])
            inFrame = n.count > 10 && n[10] != 0
        }

        /// The crop in the view's points, for a view `width` points wide.
        func crop(inViewOf width: CGFloat) -> CGRect {
            let scale = width / viewport.width
            return CGRect(x: crop.minX * scale, y: crop.minY * scale, width: crop.width * scale, height: crop.height * scale)
        }
    }

    // MARK: - Scripts

    /// What every script shares: finding videos (in open shadow roots too),
    /// measuring one, and making it the one that floats.
    private static let helpers = """
        function hopVideos(root, out) {
          out = out || [];
          var found = root.querySelectorAll('video'), playing = false;
          for (var i = 0; i < found.length; i++) {
            var f = found[i];
            out.push(f);
            playing = playing || (!f.paused && !f.ended && !f.muted && f.volume > 0);
          }
          // Players' shadow roots too, unless the page already has a video playing with sound.
          if (root === document && playing) return out;
          var all = root.querySelectorAll('*');
          for (var j = 0; j < all.length; j++) { if (all[j].shadowRoot) hopVideos(all[j].shadowRoot, out); }
          return out;
        }
        function hopMeasure(v) {
          var r = v.getBoundingClientRect(), s = getComputedStyle(v);
          var x = r.left + (parseFloat(s.borderLeftWidth) || 0) + (parseFloat(s.paddingLeft) || 0);
          var y = r.top + (parseFloat(s.borderTopWidth) || 0) + (parseFloat(s.paddingTop) || 0);
          var w = r.width - (parseFloat(s.borderLeftWidth) || 0) - (parseFloat(s.borderRightWidth) || 0)
                - (parseFloat(s.paddingLeft) || 0) - (parseFloat(s.paddingRight) || 0);
          var h = r.height - (parseFloat(s.borderTopWidth) || 0) - (parseFloat(s.borderBottomWidth) || 0)
                - (parseFloat(s.paddingTop) || 0) - (parseFloat(s.paddingBottom) || 0);
          var vw = v.videoWidth, vh = v.videoHeight, fit = s.objectFit;
          if (vw > 0 && vh > 0 && w > 0 && h > 0 && fit !== 'fill' && fit !== 'cover') {
            var scale = Math.min(w / vw, h / vh);
            if (fit === 'scale-down' || fit === 'none') scale = Math.min(scale, 1);
            var cw = vw * scale, ch = vh * scale;
            x += (w - cw) / 2; y += (h - ch) / 2; w = cw; h = ch;
          }
          var iw = window.innerWidth, ih = window.innerHeight;
          return { x: x, y: y, w: w, h: h, iw: iw, ih: ih,
                   shown: Math.max(0, Math.min(x + w, iw) - Math.max(x, 0)) * Math.max(0, Math.min(y + h, ih) - Math.max(y, 0)) };
        }
        function hopAnswer(v) {
          var m = hopMeasure(v), frame = v.tagName === 'IFRAME';
          var x0 = Math.max(m.x, 0), y0 = Math.max(m.y, 0), x1 = Math.min(m.x + m.w, m.iw), y1 = Math.min(m.y + m.h, m.ih);
          // Mostly out of view, hidden or of no size: nothing worth showing.
          var w = x1 - x0, h = y1 - y0;
          if (w <= 1 || h <= 1 || (w < m.w * 0.5 && w < m.iw * 0.9) || (h < m.h * 0.5 && h < m.ih * 0.9)) return 'hidden';
          return JSON.stringify([x0, y0, Math.max(0, x1 - x0), Math.max(0, y1 - y0), v.videoWidth || 0, v.videoHeight || 0,
                                 !frame && v.paused ? 1 : 0, !frame && v.muted ? 1 : 0, m.iw, m.ih, frame ? 1 : 0]);
        }
        // Whole in view, or as much of it as fits: the window shows what the page draws.
        function hopInView(v) {
          var m = hopMeasure(v);
          if (m.w * m.h <= 0 || m.shown >= Math.min(m.w * m.h, m.iw * m.ih) * 0.98) return;
          if (Date.now() - (window.__hopScrolled || 0) < 1500) return;
          window.__hopScrolled = Date.now();
          window.__hopMoved = true;
          v.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
        }
        // The window never takes the keys, so nothing in a floating page is
        // being typed in: a field that takes the focus anyway (a site's
        // search box opening over the video, as YouTube's did) lets go of it.
        function hopEditable(e) {
          if (!e || e.nodeType !== 1) return false;
          if (e.isContentEditable) return true;
          var t = e.tagName;
          if (t === 'TEXTAREA' || t === 'SELECT') return true;
          return t === 'INPUT' && !/^(button|submit|reset|checkbox|radio|range|color|file|image|hidden)$/i.test(e.type || '');
        }
        function hopUnfocus() {
          var a = document.activeElement;
          while (a && a.shadowRoot && a.shadowRoot.activeElement) a = a.shadowRoot.activeElement;
          if (hopEditable(a)) a.blur();
        }
        function hopGuardFocus() {
          if (!window.__hopFocusGuard) {
            window.__hopFocusGuard = function (event) {
              if (!window.__hopFloat) return;
              var path = event.composedPath ? event.composedPath() : [];
              var target = path[0] || event.target;
              if (hopEditable(target)) target.blur();
            };
            document.addEventListener('focusin', window.__hopFocusGuard, true);
            // A page coming back into focus only says "focus" to its field.
            window.addEventListener('focus', window.__hopFocusGuard, true);
          }
          hopUnfocus();
        }
        function hopBegin(v) {
          if (window.__hopFloat && window.__hopFloat !== v) {
            window.__hopFloat.removeAttribute('\(mark)');
            window.__hopFloat.removeAttribute('\(requestedAttr)');
          }
          if (!window.__hopScroll) window.__hopScroll = [window.scrollX, window.scrollY];
          window.__hopFloat = v;
          v.setAttribute('\(mark)', '');
          if (document.documentElement) {
            if (v.getRootNode && v.getRootNode() !== document) {
              document.documentElement.setAttribute('\(shadowAttr)', '');
            } else {
              document.documentElement.removeAttribute('\(shadowAttr)');
            }
          }
          window.__hopScrolled = 0;
          hopGuardFocus();
          hopInView(v);
          return hopAnswer(v);
        }
        """

    /// Picks the video to float, and makes it the one. `byHand` (⇧⌘P): any
    /// video can go, playing ones first. By itself, only one you'd miss:
    /// playing with sound, of some size (scrolled out of view is fine: the
    /// comments under a video), not a short clip, never a muted preview, ad
    /// or background loop. The one most on screen wins, then the biggest.
    /// With no video of its own, a page's embedded player (a frame from a
    /// video site, or one let go full screen or picture in picture): by
    /// hand, or by itself while the page plays sound (`audible`). Answers
    /// the video's measure (see Picture), or "none" (or, as a dry run for
    /// tests, "would-pick:" and the video's id).
    static func pick(byHand: Bool, audible pageAudible: Bool = false, dryRun: Bool = false) -> String {
        """
        (function () {
          \(helpers)
          var byHand = \(byHand ? "true" : "false"), dryRun = \(dryRun ? "true" : "false");
          var pageAudible = \(pageAudible ? "true" : "false");
          var videos = hopVideos(document);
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
            var area = hopMeasure(v).shown;
            if (!byHand) {
              if (!playing(v) || !audible(v) || v.disablePictureInPicture) continue;
              if (size(v) < 200 * 112) continue;
              if (isFinite(v.duration) && v.duration < 20) continue;
            } else if (area <= 0 && !playing(v)) {
              continue;
            }
            if (size(v) < 4) continue;
            var score = [playing(v) ? 1 : 0, audible(v) ? 1 : 0, area, size(v)];
            if (!best || better(score, bestScore)) { bestScore = score; best = v; }
          }
          if (!best && (byHand || pageAudible)) {
            var frames = document.querySelectorAll('iframe'), bestArea = 0;
            var players = /youtube(-nocookie)?\\.com|vimeo\\.com|dailymotion\\.com|twitch\\.tv|wistia|streamable\\.com|jwplayer|brightcove|vidyard|loom\\.com|bilibili|ted\\.com|facebook\\.com\\/plugins\\/video/i;
            for (var f = 0; f < frames.length; f++) {
              var frame = frames[f], m = hopMeasure(frame);
              if (m.w < 200 || m.h < 112 || (m.shown <= 0 && !byHand)) continue;
              var allow = frame.getAttribute('allow') || '';
              if (!/picture-in-picture|fullscreen/.test(allow) && !frame.hasAttribute('allowfullscreen') && !players.test(frame.src || '')) continue;
              var frameArea = Math.max(m.shown, 1) * 1e6 + m.w * m.h;
              if (frameArea > bestArea) { bestArea = frameArea; best = frame; }
            }
          }
          if (!best) return 'none';
          if (dryRun) return 'would-pick:' + (best.id || '');
          return hopBegin(best);
        })();
        """
    }

    /// The video the page asked to float (its picture in picture button),
    /// made the one: its measure, or "none".
    static let adopt = """
        (function () {
          \(helpers)
          var v = window.__hopFloat;
          if (!v || !v.isConnected) return 'none';
          return hopBegin(v);
        })();
        """

    /// The floating video's measure now, kept in view; "gone" once it's
    /// out of the page (the page moved on, or replaced it).
    static let track = """
        (function () {
          \(helpers)
          var v = window.__hopFloat;
          if (!v || !v.isConnected) return 'gone';
          hopUnfocus();
          hopInView(v);
          return hopAnswer(v);
        })();
        """

    /// The video back in its page as it was: the page scrolled back to
    /// where it was before the video was brought into view.
    static let release = """
        (function () {
          var v = window.__hopFloat;
          var hadMark = v && v.hasAttribute && v.hasAttribute('\(mark)');
          var hadRequested = v && v.hasAttribute && v.hasAttribute('\(requestedAttr)');
          if (v) {
            v.removeAttribute('\(mark)');
            v.removeAttribute('\(requestedAttr)');
          }
          if (document.documentElement) {
            document.documentElement.removeAttribute('\(shadowAttr)');
          }
          var to = window.__hopScroll;
          if (to && window.__hopMoved) window.scrollTo({ left: to[0], top: to[1], behavior: 'instant' });
          window.__hopFloat = null; window.__hopScroll = null; window.__hopScrolled = 0; window.__hopMoved = false;
          if (v && hadRequested) {
            try { v.dispatchEvent(new Event('leavepictureinpicture', { bubbles: true })); } catch (e) {}
          }
          if (v && hadMark) {
            try { v.dispatchEvent(new Event('webkitpresentationmodechanged')); } catch (e) {}
          }
          return 'released';
        })();
        """

    enum Control: String { case playPause, mute, pause, skipBack, skipForward }

    /// The window's buttons, on the floating video.
    static func control(_ control: Control) -> String {
        """
        (function () {
          var v = window.__hopFloat;
          if (!v || typeof v.pause !== 'function') return 'none';
          switch ('\(control.rawValue)') {
            case 'playPause': if (v.paused || v.ended) { var p = v.play(); if (p && p.catch) p.catch(function () {}); } else v.pause(); break;
            case 'mute': v.muted = !v.muted; break;
            case 'pause': v.pause(); break;
            case 'skipBack': if (isFinite(v.currentTime)) v.currentTime = Math.max(0, v.currentTime - 10); break;
            case 'skipForward': if (isFinite(v.currentTime)) v.currentTime = isFinite(v.duration) ? Math.min(v.duration, v.currentTime + 10) : v.currentTime + 10; break;
          }
          return v.paused ? 'paused' : 'playing';
        })();
        """
    }

    static func run(_ script: String, in webView: WKWebView) async -> String {
        (try? await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)) as? String ?? "none"
    }

    // MARK: - The page's own button

    /// Pages ask for picture in picture themselves (a player's button), the
    /// standard way or Safari's. Those calls go to Hop's window instead: the
    /// page's script raises an event on the video, and Hop's world, which
    /// alone talks to Hop, passes it on, only right after a click or key
    /// (as WebKit would ask). Pages see no handler of Hop's (see Passkeys).
    static let scripts: [WKUserScript] = [
        WKUserScript(source: relay, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient),
        WKUserScript(source: pageScript, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page),
    ]

    private static var relay: String {
        """
        (() => {
          document.addEventListener('\(channel)', (event) => {
            const path = event.composedPath ? event.composedPath() : [];
            const video = path[0] || event.target;
            if (!(video instanceof HTMLVideoElement)) return;
            const kind = String(event.detail);
            if (kind === 'float') {
              if (navigator.userActivation && !navigator.userActivation.isActive) return;
              // One floats at a time: the one before isn't marked any more.
              if (window.__hopFloat && window.__hopFloat !== video) window.__hopFloat.removeAttribute('\(mark)');
              window.__hopFloat = video;
            } else if (kind !== 'exit') {
              return;
            }
            window.webkit.messageHandlers.\(handlerName).postMessage(kind);
          }, true);
        })();
        """
    }

    private static var pageScript: String {
        """
        (() => {
          const CH = '\(channel)', MARK = '\(mark)', SHADOW = '\(shadowAttr)', REQUESTED = '\(requestedAttr)';
          const V = window.HTMLVideoElement && HTMLVideoElement.prototype, D = Document.prototype;
          if (!V) return;
          let cached = null;
          const findInShadows = (root) => {
            if (!root || !root.querySelectorAll) return null;
            const direct = root.querySelector('video[' + MARK + ']');
            if (direct) return direct;
            const all = root.querySelectorAll('*');
            for (let i = 0; i < all.length; i++) {
              if (all[i].shadowRoot) {
                const nested = findInShadows(all[i].shadowRoot);
                if (nested) return nested;
              }
            }
            return null;
          };
          const floating = () => {
            if (cached && cached.isConnected && cached.hasAttribute(MARK)) return cached;
            cached = null;
            const direct = document.querySelector('video[' + MARK + ']');
            if (direct) { cached = direct; return direct; }
            const docEl = document.documentElement;
            if (!docEl || !docEl.hasAttribute(SHADOW)) return null;
            const nested = findInShadows(document);
            cached = nested;
            return nested;
          };
          const raise = (video, kind) => video.dispatchEvent(new CustomEvent(CH, { detail: kind, bubbles: true, composed: true }));
          const pipWindow = new EventTarget();
          Object.defineProperties(pipWindow, { width: { get: () => 0 }, height: { get: () => 0 }, onresize: { value: null, writable: true } });
          const define = (target, name, value) => Object.defineProperty(target, name, { value, configurable: true, writable: true });
          const getter = (target, name, get) => Object.defineProperty(target, name, { get, configurable: true });
          const fireEnter = (video) => {
            Promise.resolve().then(() => {
              if (!video.hasAttribute(MARK)) return;
              try {
                const ev = new Event('enterpictureinpicture', { bubbles: true });
                Object.defineProperty(ev, 'pictureInPictureWindow', { value: pipWindow });
                video.dispatchEvent(ev);
              } catch (e) {}
              try { video.dispatchEvent(new Event('webkitpresentationmodechanged')); } catch (e) {}
            });
          };
          define(V, 'requestPictureInPicture', function requestPictureInPicture() {
            if (this.disablePictureInPicture) return Promise.reject(new DOMException('Picture in picture is turned off for this video.', 'InvalidStateError'));
            if (navigator.userActivation && !navigator.userActivation.isActive) return Promise.reject(new DOMException('A click or key press is needed.', 'NotAllowedError'));
            if (document.fullscreenElement && typeof document.exitFullscreen === 'function') {
              try { document.exitFullscreen().catch(() => {}); } catch (e) {}
            }
            // Floating from now, as the page will check; Hop takes the mark off if it can't.
            cached = this;
            this.setAttribute(MARK, '');
            this.setAttribute(REQUESTED, '');
            if (document.documentElement) {
              if (this.getRootNode && this.getRootNode() !== document) {
                document.documentElement.setAttribute(SHADOW, '');
              } else {
                document.documentElement.removeAttribute(SHADOW);
              }
            }
            raise(this, 'float');
            fireEnter(this);
            return Promise.resolve(pipWindow);
          });
          define(D, 'exitPictureInPicture', function exitPictureInPicture() {
            const video = floating();
            if (!video) return Promise.reject(new DOMException('No video is in picture in picture.', 'InvalidStateError'));
            raise(video, 'exit');
            return Promise.resolve();
          });
          getter(D, 'pictureInPictureElement', function () { return this === document ? floating() : null; });
          getter(D, 'pictureInPictureEnabled', () => true);
          const mode = Object.getOwnPropertyDescriptor(V, 'webkitPresentationMode');
          const setMode = V.webkitSetPresentationMode, supports = V.webkitSupportsPresentationMode;
          define(V, 'webkitSupportsPresentationMode', function webkitSupportsPresentationMode(name) {
            if (name === 'picture-in-picture') return !this.disablePictureInPicture;
            return supports ? supports.call(this, name) : name === 'inline';
          });
          define(V, 'webkitSetPresentationMode', function webkitSetPresentationMode(name) {
            if (name === 'picture-in-picture') { if (!this.hasAttribute(MARK)) this.requestPictureInPicture().catch(() => {}); return; }
            if (this.hasAttribute(MARK)) { raise(this, 'exit'); if (name === 'inline') return; }
            if (setMode) return setMode.call(this, name);
          });
          getter(V, 'webkitPresentationMode', function () {
            if (this.hasAttribute(MARK)) {
              const native = mode && mode.get ? mode.get.call(this) : 'inline';
              if (native !== 'fullscreen') return 'picture-in-picture';
            }
            return mode && mode.get ? mode.get.call(this) : 'inline';
          });
        })();
        """
    }
}

/// The page's own picture in picture button, passed on by Hop's world.
final class FloatHandler: NSObject, WKScriptMessageHandler {
    private weak var browser: Browser?

    init(browser: Browser) {
        self.browser = browser
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let webView = message.webView,
              let browser = Browser.owning(webView) ?? browser else { return }
        switch message.body as? String {
        case "float": browser.floatRequested(by: webView)
        case "exit": if FloatWindow.shared.page === webView { FloatWindow.shared.end() }
        default: break
        }
    }
}
