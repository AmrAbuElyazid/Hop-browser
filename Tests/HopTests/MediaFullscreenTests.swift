import AppKit
import Foundation
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// Phase A: fullscreen safety, AirPods/Now Playing arbitration, autoplay,
    /// inline video keys, PiP shadow DOM & skip controls, and media grace.
    @MainActor @Suite(.serialized) struct MediaFullscreenTests {
        init() { _ = Scratch.folder }

        private final class LoadWaiter: NSObject, WKNavigationDelegate {
            var continuation: CheckedContinuation<Void, Never>?
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
                continuation?.resume()
                continuation = nil
            }
        }

        private final class FakeMediaTab: HandsMediaKeysBack {
            var handedBack = 0
            func handBackMediaKeys() { handedBack += 1 }
        }

        private func makePage(_ html: String, scripts: [WKUserScript] = []) async -> (WKWebView, LoadWaiter) {
            let config = WKWebViewConfiguration.forTests
            let controller = WKUserContentController()
            scripts.forEach(controller.addUserScript)
            config.userContentController = controller
            let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
            let waiter = LoadWaiter()
            webView.navigationDelegate = waiter
            await withCheckedContinuation { continuation in
                waiter.continuation = continuation
                webView.loadHTMLString(html, baseURL: URL(string: "https://example.test/"))
            }
            return (webView, waiter)
        }

        @Test func mediaKeysKeeperArbitratesCleanly() {
            let keeper = MediaKeysKeeper(watching: false)
            var isActive = true
            var keepInBG = false
            keeper.active = { isActive }
            keeper.keepsInBackground = { keepInBG }

            let a = FakeMediaTab()
            let b = FakeMediaTab()

            // Tab A pauses while Hop is active -> keeps media keys when quiet timer fires.
            #expect(keeper.paused(a) == nil)
            #expect(!keeper.handsBack(a))
            #expect(keeper.keeping)

            // Tab B starts playing -> Tab A immediately yields media keys.
            #expect(keeper.played(b) === a)
            #expect(!keeper.keeping)

            // Tab B pauses -> keeps keys while Hop is active.
            #expect(keeper.paused(b) == nil)
            #expect(!keeper.handsBack(b))
            #expect(keeper.keeping)

            // Hop moves to the background -> Tab B hands keys back so other apps get AirPods.
            isActive = false
            #expect(keeper.left() === b)
            #expect(!keeper.keeping)

            // Opt-in: keeping keys in the background preserves Tab B on resign active.
            keepInBG = true
            #expect(keeper.paused(b) == nil)
            #expect(!keeper.handsBack(b))
            #expect(keeper.left() == nil)
            #expect(keeper.keeping)

            // Turning opt-in off while in the background immediately hands keys back.
            keepInBG = false
            keeper.settingChanged()
            #expect(b.handedBack == 1)
            #expect(!keeper.keeping)
        }

        @Test func autoplayPolicyAndSettingsDecodeBackwardCompatibly() throws {
            // Old state.json without autoplay / keepsMediaKeys / showsMiniPlayer decodes cleanly.
            let oldJSON = #"{"searchEngine":"google","blockAds":true}"#.data(using: .utf8)!
            let decoded = try JSONDecoder().decode(AppSettings.self, from: oldJSON)
            #expect(decoded.autoplay == .stopWithSound)
            #expect(decoded.keepsMediaKeys == false)
            #expect(decoded.showsMiniPlayer == true)

            #expect(AutoplayPolicy.stopWithSound.mediaTypes == .audio)
            #expect(AutoplayPolicy.never.mediaTypes == .all)
            #expect(AutoplayPolicy.allowAll.mediaTypes == [])

            // Full round-trip preserves explicit settings.
            var custom = decoded
            custom.autoplay = .never
            custom.keepsMediaKeys = true
            custom.showsMiniPlayer = false
            let encoded = try JSONEncoder().encode(custom)
            let restored = try JSONDecoder().decode(AppSettings.self, from: encoded)
            #expect(restored.autoplay == .never)
            #expect(restored.keepsMediaKeys == true)
            #expect(restored.showsMiniPlayer == false)
        }

        @Test func videoKeysControlsInlineVideoWithoutHijackingInputs() async throws {
            let (webView, waiter) = await makePage("""
                <!doctype html><html><body>
                <video id="v" controls width="400" height="240"></video>
                <input id="field" type="text">
                </body></html>
                """, scripts: [VideoKeys.script])
            _ = waiter

            // Stub media playback properties in Hop's `.defaultClient` world where VideoKeys runs.
            _ = try await webView.evaluateJavaScript("""
                (function() {
                  var v = document.getElementById('v');
                  var _paused = true, _time = 20;
                  Object.defineProperty(v, 'paused', { get: function() { return _paused; }, configurable: true });
                  Object.defineProperty(v, 'ended', { get: function() { return false; }, configurable: true });
                  Object.defineProperty(v, 'duration', { get: function() { return 120; }, configurable: true });
                  Object.defineProperty(v, 'currentTime', {
                    get: function() { return _time; },
                    set: function(x) { _time = x; },
                    configurable: true
                  });
                  v.play = function() { _paused = false; return Promise.resolve(); };
                  v.pause = function() { _paused = true; };
                  return 0;
                })()
                """, in: nil, contentWorld: .defaultClient)

            // Space toggles a focused `<video controls>`.
            let afterSpace = try await webView.evaluateJavaScript("""
                (function() {
                  var v = document.getElementById('v');
                  var ev = new KeyboardEvent('keydown', { key: ' ', code: 'Space', bubbles: true, cancelable: true });
                  v.dispatchEvent(ev);
                  return [v.paused, ev.defaultPrevented];
                })()
                """, in: nil, contentWorld: .defaultClient) as? [Any]
            #expect(afterSpace?.first as? Bool == false)
            #expect(afterSpace?.last as? Bool == true)

            // ArrowRight seeks +5s, ArrowLeft seeks -5s.
            let afterSeek = try await webView.evaluateJavaScript("""
                (function() {
                  var v = document.getElementById('v');
                  v.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowRight', code: 'ArrowRight', bubbles: true, cancelable: true }));
                  var t1 = v.currentTime;
                  v.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowLeft', code: 'ArrowLeft', bubbles: true, cancelable: true }));
                  var t2 = v.currentTime;
                  return [t1, t2];
                })()
                """, in: nil, contentWorld: .defaultClient) as? [Double]
            #expect(afterSeek == [25, 20])

            // When an <input> receives Space, VideoKeys does NOT hijack it.
            let whileTyping = try await webView.evaluateJavaScript("""
                (function() {
                  var inp = document.getElementById('field');
                  var v = document.getElementById('v');
                  var wasPaused = v.paused;
                  var ev = new KeyboardEvent('keydown', { key: ' ', code: 'Space', bubbles: true, cancelable: true });
                  inp.dispatchEvent(ev);
                  return [v.paused === wasPaused, ev.defaultPrevented];
                })()
                """, in: nil, contentWorld: .defaultClient) as? [Bool]
            #expect(whileTyping == [true, false])
        }

        @Test func floatingVideoShadowDOMEventsAndSkipControlsWork() async throws {
            let (webView, waiter) = await makePage("""
                <!doctype html><html><body>
                <div id="host"></div>
                <script>
                  var root = document.getElementById('host').attachShadow({ mode: 'open' });
                  root.innerHTML = '<video id="sv" width="400" height="240"></video>';
                  var v = root.getElementById('sv');
                  window.__events = [];
                  v.addEventListener('leavepictureinpicture', function() { window.__events.push('leave'); });
                  v.addEventListener('webkitpresentationmodechanged', function() { window.__events.push('mode'); });
                  var _time = 15;
                  Object.defineProperty(v, 'duration', { get: function() { return 20; }, configurable: true });
                  Object.defineProperty(v, 'currentTime', {
                    get: function() { return _time; },
                    set: function(x) { _time = x; },
                    configurable: true
                  });
                </script></body></html>
                """, scripts: FloatingVideo.scripts)
            _ = waiter

            // Mark the shadow-DOM video as floating and confirm document.pictureInPictureElement finds it.
            let foundInShadow = try await webView.evaluateJavaScript("""
                (function() {
                  var v = document.getElementById('host').shadowRoot.getElementById('sv');
                  v.setAttribute('\(FloatingVideo.mark)', '');
                  return document.pictureInPictureElement === v && v.webkitPresentationMode === 'picture-in-picture';
                })()
                """) as? Bool
            #expect(foundInShadow == true)

            // Wire window.__hopFloat in .defaultClient, test skipBack & skipForward clamping, then release.
            _ = try await webView.evaluateJavaScript("""
                (function() {
                  var v = document.getElementById('host').shadowRoot.getElementById('sv');
                  var _time = 15;
                  Object.defineProperty(v, 'duration', { get: function() { return 20; }, configurable: true });
                  Object.defineProperty(v, 'currentTime', {
                    get: function() { return _time; },
                    set: function(x) { _time = x; },
                    configurable: true
                  });
                  window.__hopFloat = v;
                  return 0;
                })()
                """, in: nil, contentWorld: .defaultClient)

            _ = await FloatingVideo.run(FloatingVideo.control(.skipForward), in: webView)
            let tForward = try await webView.evaluateJavaScript(
                "document.getElementById('host').shadowRoot.getElementById('sv').currentTime",
                in: nil, contentWorld: .defaultClient) as? Double
            #expect(tForward == 20) // clamped to duration

            _ = await FloatingVideo.run(FloatingVideo.control(.skipBack), in: webView)
            _ = await FloatingVideo.run(FloatingVideo.control(.skipBack), in: webView)
            _ = await FloatingVideo.run(FloatingVideo.control(.skipBack), in: webView)
            let tBack = try await webView.evaluateJavaScript(
                "document.getElementById('host').shadowRoot.getElementById('sv').currentTime",
                in: nil, contentWorld: .defaultClient) as? Double
            #expect(tBack == 0) // clamped to 0

            _ = await FloatingVideo.run(FloatingVideo.release, in: webView)
            let events = try await webView.evaluateJavaScript("window.__events") as? [String]
            #expect(events == ["leave", "mode"])
            let cleared = try await webView.evaluateJavaScript("document.pictureInPictureElement === null") as? Bool
            #expect(cleared == true)
        }

        @Test func mediaGraceMuteAndBackgroundAudioTabs() throws {
            let browser = Scratch.browser()
            let t1 = browser.newTab(URL(string: "https://one.example/")!)
            let t2 = browser.newTab(URL(string: "https://two.example/")!)
            // t2 is now selected, t1 is in the background.
            #expect(browser.selectedTab === t2)

            // Mute toggle updates state cleanly.
            #expect(!t1.isMuted)
            browser.toggleMute(t1)
            #expect(t1.isMuted)
            browser.toggleMute(t1)
            #expect(!t1.isMuted)

            // Background playing tab appears in backgroundAudioTabs; visible & floating tabs do not.
            t1.isPlayingAudio = true
            t1.lastHeard = Date.now.addingTimeInterval(-10)
            t2.isPlayingAudio = true
            t2.lastHeard = Date.now
            #expect(browser.backgroundAudioTabs.map(\.id) == [t1.id])

            t1.videoFloating = true
            #expect(browser.backgroundAudioTabs.isEmpty)
            t1.videoFloating = false

            // Mini-player paused tab stays in backgroundAudioTabs until selected.
            t1.isPlayingAudio = false
            t1.miniPlayerPaused = true
            #expect(browser.backgroundAudioTabs.map(\.id) == [t1.id])
            browser.select(t1)
            #expect(!t1.miniPlayerPaused)
            #expect(browser.backgroundAudioTabs.map(\.id) == [t2.id])

            // Paused-media grace (2h) protects a recently heard background tab from sleep & archive.
            browser.settings.sleepAfter = .thirtyMinutes
            browser.settings.archiveAfter = .twelveHours
            t2.isPlayingAudio = false
            t2.lastActive = Date.now.addingTimeInterval(-3600)
            t2.lastHeard = Date.now.addingTimeInterval(-1800) // 30m ago < 2h grace
            browser.runHousekeeping(now: .now)
            #expect(t2.isAwake)

            // Fullscreen & audio-playing tabs are always protected by keepsPage.
            t2.isFullscreen = true
            #expect(t2.keepsPage)
            t2.isFullscreen = false
            t2.isPlayingAudio = true
            #expect(t2.keepsPage)
            t2.isPlayingAudio = false
            #expect(!t2.keepsPage)
        }

        @Test func youTubeSkipperDoesNotFastForwardVideoPlaybackRate() {
            #expect(!Blocker.youTubeSkipper.source.contains("playbackRate"))
        }

        @Test func webHostPreservesFullscreenPlaceholderAndSwallowsUnusedEscape() {
            let browser = Scratch.browser()
            let tab = browser.newTab(URL(string: "https://example.test/")!)
            guard let webView = tab.webView else {
                Issue.record("Expected awake webView")
                return
            }
            let host = WebHost()
            host.frame = NSRect(x: 0, y: 0, width: 640, height: 480)

            // Fake a fullscreen placeholder subview as WebKit leaves inside the host.
            final class WKFullScreenPlaceholderView: NSView {}
            let placeholder = WKFullScreenPlaceholderView(frame: host.bounds)
            host.addSubview(placeholder)

            #expect(PageView.isFullscreenPlaceholder(placeholder))
            // Updating while placeholder is in place keeps the placeholder alive.
            host.show(webView, isFocused: false, visible: true, keepAliveHidden: false)
            #expect(placeholder.superview === host)
            // Escape inside WebHost is a safe no-op (never exits window fullscreen).
            host.cancelOperation(nil)
        }
    }
}
