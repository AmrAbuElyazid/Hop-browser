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

        private final class FakeMediaTab: HandsMediaKeysBack {
            var handedBack = 0
            func handBackMediaKeys() { handedBack += 1 }
        }

        private func makePage(_ html: String, scripts: [WKUserScript] = []) async throws -> WKWebView {
            let config = WKWebViewConfiguration.forTests
            let controller = WKUserContentController()
            scripts.forEach(controller.addUserScript)
            config.userContentController = controller
            let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
            try await PageLoader.load(html, in: webView)
            return webView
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
            let webView = try await makePage("""
                <!doctype html><html><body>
                <video id="v" controls width="400" height="240"></video>
                <input id="field" type="text">
                </body></html>
                """, scripts: [VideoKeys.script])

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
            let webView = try await makePage("""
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

            // Mark the shadow-DOM video as floating and confirm O(1) guard + shadow lookup work.
            let beforeActive = try await webView.evaluateJavaScript("document.pictureInPictureElement === null") as? Bool
            #expect(beforeActive == true)

            let foundInShadow = try await webView.evaluateJavaScript("""
                (function() {
                  var v = document.getElementById('host').shadowRoot.getElementById('sv');
                  v.setAttribute('\(FloatingVideo.mark)', '');
                  v.setAttribute('\(FloatingVideo.requestedAttr)', '');
                  document.documentElement.setAttribute('\(FloatingVideo.shadowAttr)', '');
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
            let cleared = try await webView.evaluateJavaScript("document.pictureInPictureElement === null && !document.documentElement.hasAttribute('\(FloatingVideo.shadowAttr)')") as? Bool
            #expect(cleared == true)

            // Auto/manual float (no requestedAttr) does NOT fire a spurious leavepictureinpicture.
            _ = try await webView.evaluateJavaScript("""
                (function() {
                  window.__events = [];
                  var v = document.getElementById('host').shadowRoot.getElementById('sv');
                  v.setAttribute('\(FloatingVideo.mark)', '');
                  document.documentElement.setAttribute('\(FloatingVideo.shadowAttr)', '');
                  return 0;
                })()
                """)
            _ = try await webView.evaluateJavaScript("""
                window.__hopFloat = document.getElementById('host').shadowRoot.getElementById('sv'); 0;
                """, in: nil, contentWorld: .defaultClient)
            _ = await FloatingVideo.run(FloatingVideo.release, in: webView)
            let autoEvents = try await webView.evaluateJavaScript("window.__events") as? [String]
            #expect(autoEvents == ["mode"])
        }

        @Test func mediaGraceRequiresSustainedPlaybackAndHousekeepingHonorsIt() async throws {
            let browser = Scratch.browser()
            let t1 = browser.newTab(URL(string: "https://one.example/")!)
            let t2 = browser.newTab(URL(string: "https://two.example/")!)
            #expect(browser.selectedTab === t2)

            // Mute toggle updates state cleanly.
            #expect(!t1.isMuted)
            browser.toggleMute(t1)
            #expect(t1.isMuted)
            browser.toggleMute(t1)
            #expect(!t1.isMuted)

            // Brief 1-second notification ping does NOT trigger the 2 h media grace.
            let t0 = Date.now
            MediaCoordinator.shared.audioChanged(true, for: t1, now: t0)
            MediaCoordinator.shared.audioChanged(false, for: t1, now: t0.addingTimeInterval(1))
            #expect(t1.lastHeard == nil)

            // Sustained playback (>= 20s) DOES set lastHeard.
            MediaCoordinator.shared.audioChanged(true, for: t1, now: t0)
            MediaCoordinator.shared.audioChanged(false, for: t1, now: t0.addingTimeInterval(25))
            #expect(t1.lastHeard != nil)

            // Background playing tab appears in backgroundAudioTabs; visible & floating tabs do not.
            t1.isPlayingAudio = true
            t1.audioStartedAt = t0
            t2.isPlayingAudio = true
            t2.audioStartedAt = t0.addingTimeInterval(5)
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

            // Actually exercise the async housekeeping sleep path:
            // With recent lastHeard (< 2h), t2 stays awake after awaiting; once expired (> 2h), t2 sleeps!
            browser.settings.sleepAfter = .thirtyMinutes
            t2.isPlayingAudio = false
            t2.audioStartedAt = nil
            t2.lastActive = Date.now.addingTimeInterval(-3600)
            t2.lastHeard = Date.now.addingTimeInterval(-1800) // 30m ago < 2h grace
            browser.runHousekeeping(now: .now)
            try await Task.sleep(for: .milliseconds(250))
            #expect(t2.isAwake)

            // Now expire lastHeard (> 2h ago) and confirm housekeeping puts t2 to sleep.
            t2.lastHeard = Date.now.addingTimeInterval(-(MediaCoordinator.pausedMediaGrace + 60))
            browser.runHousekeeping(now: .now)
            for _ in 0..<80 where t2.isAwake {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(!t2.isAwake)

            // Fullscreen & audio-playing tabs are always protected by keepsPage.
            t1.isFullscreen = true
            #expect(t1.keepsPage)
            t1.isFullscreen = false
            t1.isPlayingAudio = true
            #expect(t1.keepsPage)
            t1.isPlayingAudio = false
            #expect(!t1.keepsPage)
        }

        /// Paused from the audio bar, a player in a frame has its whole page's
        /// media held. However its tab comes back on screen, the hold goes.
        @Test func aPagePausedFromTheAudioBarIsLetGoHoweverItsTabComesBack() async throws {
            // A tenth of a second of 8-bit silence.
            var sound = Data("RIFF".utf8)
            func add(_ value: UInt32, bytes: Int = 4) { withUnsafeBytes(of: value.littleEndian) { sound.append(contentsOf: $0.prefix(bytes)) } }
            add(836); sound.append(Data("WAVEfmt ".utf8)); add(16); add(1, bytes: 2); add(1, bytes: 2)
            add(8000); add(8000); add(1, bytes: 2); add(8, bytes: 2)
            sound.append(Data("data".utf8)); add(800); sound.append(Data(repeating: 128, count: 800))
            let silence = sound.base64EncodedString()

            func check(_ route: String, _ comeBack: (Browser, _ home: Space, _ away: Space) async throws -> Void) async throws {
                let browser = Scratch.browser()
                defer { browser.library.teardownForTests() }
                let home = browser.currentSpace
                let tab = browser.newTab(nil)
                let webView = try #require(tab.webView)
                try await PageLoader.load("<audio id='a' src='data:audio/wav;base64,\(silence)'></audio>", in: webView)
                let away = browser.createSpace(name: "Away", tint: .green, profileID: home.profileID)
                tab.miniPlayerPaused = true
                tab.miniPlayerSuspended = true
                await webView.setAllMediaPlaybackSuspended(true)
                #expect(await webView.requestMediaPlaybackState() == .suspended, "\(route)")
                #expect(browser.backgroundAudioTabs.map(\.id) == [tab.id], "\(route)")

                try await comeBack(browser, home, away)
                #expect(browser.selectedTab === tab, "\(route)")
                #expect(!tab.miniPlayerPaused && !tab.miniPlayerSuspended, "\(route)")
                let deadline = Date.now.addingTimeInterval(5)
                while await webView.requestMediaPlaybackState() == .suspended, .now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(await webView.requestMediaPlaybackState() != .suspended, "\(route)")
            }
            try await check("choosing the tab") { browser, home, _ in browser.select(browser.tabs[home.selectedTabID!]!) }
            try await check("switching space") { browser, home, _ in browser.switchToSpace(home) }
            try await check("deleting the space in front") { browser, _, away in browser.delete(away) }
            try await check("deleting it in another window") { browser, _, away in
                let other = try #require(Browser.makeWindow(id: UUID(), library: browser.library))
                defer { other.closeWindow() }
                other.delete(try #require(other.space(away.id)))
                await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            }
        }

        @Test func closeFullscreenTabTargetsExactTabIncludingLittleHopAndPeek() {
            let browser = Scratch.browser()
            let mainTab = browser.newTab(URL(string: "https://main.example/")!)
            let littleID = browser.openLittle(URL(string: "https://little.example/")!)
            guard let littleTab = browser.littleTab(littleID) else {
                Issue.record("Expected Little Hop tab")
                return
            }
            // Even when activeLittleID is nil (e.g. Little Hop resigned key to WKFullScreenWindow),
            // closing the fullscreen Little Hop tab leaves the main window's selected tab intact!
            browser.activeLittleID = nil
            browser.closeFullscreenTab(littleTab)
            #expect(browser.littleTab(littleID) == nil)
            #expect(browser.selectedTab === mainTab)
            #expect(browser.tabs[mainTab.id] === mainTab)
        }

        @Test func fullScreenReturnSuppressionAndAudioWatchDeinit() {
            let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 400, height: 300),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.orderBack(nil)
            defer { window.orderOut(nil) }

            let now = ProcessInfo.processInfo.systemUptime
            defer { FullScreenReturn.resetSuppression() }
            // Suppressed during exitFullscreen window -> returning yields nil.
            FullScreenReturn.suppress(for: 2.0, now: now)
            #expect(FullScreenReturn.returning(left: window, key: nil, clicked: false, now: now + 0.5, fills: { _ in true }) == nil)
            // After suppression expires -> returning yields the fullscreen window.
            #expect(FullScreenReturn.returning(left: window, key: nil, clicked: false, now: now + 3.0, fills: { _ in true }) === window)

            // AudioWatch detaches its observer in deinit so subsequent webView teardown doesn't crash.
            let config = WKWebViewConfiguration.forTests
            let webView = WKWebView(frame: .zero, configuration: config)
            do {
                let watch = AudioWatch()
                watch.watch(webView) { _ in }
            }
            webView.closePage()
        }

        @Test func youTubeSkipperDoesNotFastForwardVideoPlaybackRate() {
            #expect(!Blocker.youTubeSkipper.source.contains("playbackRate"))
        }

        @Test func webHostPreservesFullscreenPlaceholderAndForwardsCancelOperation() {
            let browser = Scratch.browser()
            let tab = browser.newTab(URL(string: "https://example.test/")!)
            guard let webView = tab.webView else {
                Issue.record("Expected awake webView")
                return
            }
            final class ResponderCatcher: NSResponder {
                var cancelled = 0
                override func cancelOperation(_ sender: Any?) { cancelled += 1 }
            }
            let catcher = ResponderCatcher()
            let host = WebHost()
            host.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
            host.nextResponder = catcher

            // Fake a fullscreen placeholder subview as WebKit leaves inside the host.
            final class WKFullScreenPlaceholderView: NSView {}
            let placeholder = WKFullScreenPlaceholderView(frame: host.bounds)
            host.addSubview(placeholder)

            #expect(PageView.isFullscreenPlaceholder(placeholder))
            host.show(webView, isFocused: false, visible: true, keepAliveHidden: false)
            #expect(placeholder.superview === host)

            // Outside macOS window fullscreen, Escape forwards cleanly via nextResponder without throwing.
            host.cancelOperation(nil)
            #expect(catcher.cancelled == 1)
        }
    }
}
