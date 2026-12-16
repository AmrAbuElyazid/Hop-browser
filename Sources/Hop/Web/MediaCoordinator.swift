// Adapted in part from Search (https://github.com/driceroland/Search),
// MediaKeys.swift, Tab.swift (AudioWatch, Muter, fullPace), NativePiP.swift
// (occlusion/App Nap keep-awake) and Player.swift.
// Copyright (c) 2026 Office Commun. MIT License; see THIRD_PARTY_NOTICES.md.

import AppKit
import WebKit

/// A tab that can yield macOS Now Playing / AirPods media-key ownership when
/// quiet so other tabs or external music apps aren't blocked.
@MainActor
protocol HandsMediaKeysBack: AnyObject {
    func handBackMediaKeys()
}

/// Arbitrates which quiet tab retains macOS Now Playing / AirPods controls:
/// - While Hop is active, the tab paused last keeps media keys so tapping
///   AirPods or Play resumes it instead of opening Music.
/// - The moment another Hop tab plays, or Hop resigns active (unless the user
///   opted into keeping keys in the background), the old paused tab hands keys
///   back so tabs never fight over AirPods.
@MainActor
final class MediaKeysKeeper {
    static let shared = MediaKeysKeeper()

    var active: () -> Bool = { NSApp?.isActive ?? false }
    var keepsInBackground: () -> Bool = { false }

    private weak var last: (any HandsMediaKeysBack)?
    private(set) var keeping = false
    private var resignObserver: NSObjectProtocol?

    init(watching: Bool = true) {
        guard watching else { return }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.left()?.handBackMediaKeys() }
        }
    }

    /// A tab stopped playing sound. Returns any other tab that was keeping keys
    /// so it releases them right away.
    @discardableResult
    func paused(_ tab: any HandsMediaKeysBack) -> (any HandsMediaKeysBack)? {
        let previous = keeping && last !== tab ? last : nil
        last = tab
        keeping = false
        return previous
    }

    /// A tab started playing sound. Clears its own kept flag and returns any
    /// *other* paused tab that was clinging to Now Playing so they never fight.
    @discardableResult
    func played(_ tab: any HandsMediaKeysBack) -> (any HandsMediaKeysBack)? {
        if last === tab {
            keeping = false
            return nil
        }
        let previous = keeping ? last : nil
        keeping = false
        if previous != nil { last = nil }
        return previous
    }

    /// Quiet timer expired for `tab`. Returns true if it should hand back now,
    /// false if it keeps keys while Hop is active (or `keepsInBackground`).
    func handsBack(_ tab: any HandsMediaKeysBack) -> Bool {
        guard last === tab, active() || keepsInBackground() else { return true }
        keeping = true
        return false
    }

    /// Hop moved to the background: returns the tab that should release keys.
    func left() -> (any HandsMediaKeysBack)? {
        guard !keepsInBackground() else { return nil }
        defer { keeping = false }
        return keeping ? last : nil
    }

    func settingChanged() {
        guard !active() else { return }
        left()?.handBackMediaKeys()
    }
}

/// Observes WebKit's private `_isPlayingAudio` property via KVO, guarded with
/// `responds(to:)` so any WebKit without it simply reports no audio. Cleans up
/// automatically in `deinit` so an observer can never dangle.
final class AudioWatch: NSObject {
    private static let key = "_isPlayingAudio"

    nonisolated(unsafe) private weak var webView: WKWebView?
    nonisolated(unsafe) private var observing = false
    private var onChange: ((Bool) -> Void)?

    deinit {
        if observing, let webView {
            webView.removeObserver(self, forKeyPath: Self.key)
            observing = false
        }
    }

    func watch(_ webView: WKWebView, _ onChange: @escaping (Bool) -> Void) {
        stop()
        guard webView.responds(to: NSSelectorFromString(Self.key)) else { return }
        self.webView = webView
        self.onChange = onChange
        webView.addObserver(self, forKeyPath: Self.key, options: [.new], context: nil)
        observing = true
    }

    /// Syncs current playback state in both directions after `tab.webView` is attached.
    func syncNow() {
        guard observing, let webView else { return }
        onChange?(webView.isPlayingAudio)
    }

    func stop() {
        if observing, let webView {
            webView.removeObserver(self, forKeyPath: Self.key)
        }
        observing = false
        onChange = nil
        webView = nil
    }

    override func observeValue(
        forKeyPath keyPath: String?,
        of object: Any?,
        change: [NSKeyValueChangeKey: Any]?,
        context: UnsafeMutableRawPointer?
    ) {
        guard keyPath == Self.key else { return }
        let playing = (change?[.newKey] as? Bool) ?? false
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.onChange?(playing) }
        }
    }
}

/// Mutes/unmutes only a page's audio output bit (bit 0) in WebKit's
/// `_mediaMutedState` bitmask, leaving camera and microphone capture untouched.
enum PageMuter {
    static func set(_ muted: Bool, on webView: WKWebView) {
        let get = NSSelectorFromString("_mediaMutedState")
        let set = NSSelectorFromString("_setPageMuted:")
        guard webView.responds(to: get), webView.responds(to: set) else { return }
        typealias Read = @convention(c) (AnyObject, Selector) -> UInt
        typealias Write = @convention(c) (AnyObject, Selector, UInt) -> Void
        let state = unsafeBitCast(webView.method(for: get), to: Read.self)(webView, get)
        unsafeBitCast(webView.method(for: set), to: Write.self)(webView, set, muted ? state | 1 : state & ~UInt(1))
    }
}

/// Applies Hop's Auto-Play policy to a page navigation's `WKWebpagePreferences`
/// so changing Settings › Auto-Play takes effect on already-open tabs too.
enum AutoplayController {
    /// Values verified on macOS 26 WebKit: 0 default, 1 allow, 2 allowWithoutSound, 3 deny.
    static func apply(_ policy: AutoplayPolicy, to preferences: WKWebpagePreferences) {
        let set = NSSelectorFromString("_setAutoplayPolicy:")
        guard preferences.responds(to: set) else { return }
        let raw: Int = switch policy {
        case .allowAll: 1
        case .stopWithSound: 2
        case .never: 3
        }
        typealias Setter = @convention(c) (AnyObject, Selector, Int) -> Void
        unsafeBitCast(preferences.method(for: set), to: Setter.self)(preferences, set, raw)
    }
}

/// Central coordinator for Hop's media lifecycle:
/// 1. Background audio DOM timer unthrottling (stops Spotify/SoundCloud stalling between tracks).
/// 2. App Nap & window-occlusion protection for floating video and camera/mic calls.
/// 3. AirPods / Now Playing hand-back after 10 s of quiet (via `MediaKeysKeeper`).
/// 4. Main-frame video-playing tracking so `Browser.screenChanged` skips silent static tabs.
@MainActor
final class MediaCoordinator {
    static let shared = MediaCoordinator()
    static let handlerName = "hopMedia"
    static let quietDelay: TimeInterval = 10
    static let timerGraceDelay: TimeInterval = 15
    /// Paused audio/video tabs stay awake for 2 hours so podcasts/music don't reset.
    static let pausedMediaGrace: TimeInterval = 2 * 3600
    /// Minimum continuous playback duration before a paused tab earns the 2 h
    /// sleep/archive grace (prevents 1-second chat pings from keeping tabs awake).
    static let sustainedPlaybackSeconds: TimeInterval = 20

    private let keepAwakeTabs = NSHashTable<BrowserTab>.weakObjects()
    /// Refcount per `WKPreferences` so popups sharing their opener's preferences
    /// never re-throttle an opener that is still playing background audio.
    private var unthrottledPrefsCount: [ObjectIdentifier: Int] = [:]
    private var activity: NSObjectProtocol?
    private var activitySweep: Timer?

    private init() {}

    // MARK: - Isolated-world scripts

    /// Injected into every frame strictly in `.defaultClient`:
    /// - Tracks trusted `play` events for clean Now Playing hand-back.
    /// - Reports main-frame `<video>` playing state (`video-playing` / `video-still`)
    ///   so tab switches don't scan static pages for floating videos.
    /// - Provides `__hopHushMedia`, `__hopStillMedia`, and `__hopResumeMedia` helpers.
    static let watchScript = WKUserScript(source: #"""
        (function () {
          if (window.__hopMedia) return;
          window.__hopMedia = true;
          var played = new WeakSet(), held = new WeakSet(), watched = new WeakSet(), toldFrame = false;

          function onPlay(e) {
            if (!e.isTrusted) return;
            var el = e.target;
            played.add(el);
            if (held.has(el)) {
              held.delete(el);
              el.muted = false;
            }
          }
          function onVolume(e) {
            if (held.has(e.target) && !e.target.muted) held.delete(e.target);
          }

          window.__hopHushMedia = function () {
            try {
              if (navigator.mediaSession && navigator.mediaSession.playbackState === 'paused') {
                navigator.mediaSession.playbackState = 'none';
              }
            } catch (e) {}
            document.querySelectorAll('audio, video').forEach(function (el) {
              if (!el.paused || el.muted || held.has(el) || !played.has(el)) return;
              if (el.webkitPresentationMode === 'picture-in-picture' || el.webkitDisplayingFullscreen) return;
              if (document.fullscreenElement && (document.fullscreenElement === el || document.fullscreenElement.contains(el))) return;
              held.add(el);
              if (!watched.has(el)) {
                watched.add(el);
                el.addEventListener('play', onPlay, true);
                el.addEventListener('volumechange', onVolume, true);
              }
              el.muted = true;
            });
            return 0;
          };

          window.__hopStillMedia = function () {
            var list = [];
            document.querySelectorAll('audio, video').forEach(function (el) {
              if (el.paused) return;
              list.push(el);
              el.pause();
            });
            window.__hopStilled = list;
            return list.length;
          };

          window.__hopResumeMedia = function () {
            var list = window.__hopStilled || [];
            window.__hopStilled = null;
            var resumed = 0;
            list.forEach(function (el) {
              if (!el.paused || !el.isConnected) return;
              resumed++;
              var p = el.play();
              if (p && p.catch) p.catch(function () {});
            });
            return resumed;
          };

          document.addEventListener('play', function (e) {
            if (!e.isTrusted) return;
            onPlay(e);
            if (!toldFrame && window.top !== window) {
              toldFrame = true;
              var h = window.webkit && webkit.messageHandlers && webkit.messageHandlers.hopMedia;
              if (h) h.postMessage('frame-plays');
            }
          }, true);
          document.addEventListener('volumechange', onVolume, true);

          if (window.top !== window) return;
          var playingVideo = false;
          function reportVideo(e) {
            if (e && e.type === 'pause' && e.isTrusted && document.visibilityState === 'hidden') return;
            var now = false;
            var videos = document.getElementsByTagName('video');
            for (var i = 0; i < videos.length; i++) {
              if (!videos[i].paused && !videos[i].ended) { now = true; break; }
            }
            if (now === playingVideo) return;
            playingVideo = now;
            var h = window.webkit && webkit.messageHandlers && webkit.messageHandlers.hopMedia;
            if (h) h.postMessage(now ? 'video-playing' : 'video-still');
          }
          ['play', 'playing', 'pause', 'ended', 'emptied'].forEach(function (name) {
            document.addEventListener(name, reportVideo, true);
          });
          document.addEventListener('visibilitychange', function () {
            if (document.visibilityState === 'visible') reportVideo();
          }, true);
          window.addEventListener('pageshow', function (e) {
            if (!e.persisted) return;
            playingVideo = null;
            reportVideo();
          });
        })();
        """#, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient)

    static let hushCall = "window.__hopHushMedia && window.__hopHushMedia(); 0"
    static let stillCall = "window.__hopStillMedia ? window.__hopStillMedia() : 0"
    static let resumeCall = "window.__hopResumeMedia ? window.__hopResumeMedia() : 0"

    // MARK: - Audio events

    func audioChanged(_ playing: Bool, for tab: BrowserTab, now: Date = .now) {
        let wasPlaying = tab.isPlayingAudio
        guard playing != wasPlaying else { return }
        tab.isPlayingAudio = playing

        tab.quietTimer?.invalidate()
        tab.quietTimer = nil
        tab.timerPaceTask?.cancel()
        tab.timerPaceTask = nil

        if playing {
            tab.audioStartedAt = now
            tab.miniPlayerPaused = false
            if tab.miniPlayerSuspended, let webView = tab.webView {
                tab.miniPlayerSuspended = false
                webView.setAllMediaPlaybackSuspended(false) {}
            }
            if let webView = tab.webView, FloatWindow.shared.holds(webView) {
                FloatWindow.shared.audioStarted(on: webView)
            }
            setFullTimerPace(true, for: tab)
            MediaKeysKeeper.shared.played(tab)?.handBackMediaKeys()
            return
        }

        let startedAt = tab.audioStartedAt
        tab.audioStartedAt = nil

        // Only award the 2 h paused-media sleep grace after real playback (≥20 s,
        // active video, or explicit mini-player pause), never a brief notification ping.
        let sustained = startedAt.map { now.timeIntervalSince($0) >= Self.sustainedPlaybackSeconds } ?? false
        if sustained || tab.hasPlayingVideo || tab.miniPlayerPaused {
            tab.lastHeard = now
        }

        // Keep full DOM timer pace briefly so players (Spotify/SoundCloud) can
        // advance cleanly to the next track before throttling resumes.
        tab.timerPaceTask = Task { [weak self, weak tab] in
            try? await Task.sleep(for: .seconds(Self.timerGraceDelay))
            guard !Task.isCancelled, let self, let tab, !tab.isPlayingAudio else { return }
            self.setFullTimerPace(false, for: tab)
        }

        MediaKeysKeeper.shared.paused(tab)?.handBackMediaKeys()
        let timer = Timer.scheduledTimer(withTimeInterval: Self.quietDelay, repeats: false) { [weak self, weak tab] _ in
            MainActor.assumeIsolated {
                guard let self, let tab else { return }
                self.quietExpired(for: tab)
            }
        }
        timer.tolerance = 1
        tab.quietTimer = timer
    }

    private func quietExpired(for tab: BrowserTab) {
        tab.quietTimer = nil
        guard !tab.isPlayingAudio, !tab.videoFloating, !tab.isFullscreen, tab.webView != nil else { return }
        guard MediaKeysKeeper.shared.handsBack(tab) else { return }
        handBackMediaKeys(for: tab)
    }

    func handBackMediaKeys(for tab: BrowserTab) {
        guard !tab.isPlayingAudio, !tab.videoFloating, !tab.isFullscreen, let webView = tab.webView else { return }
        webView.evaluateJavaScript(Self.hushCall, in: nil, in: .defaultClient) { _ in }
        for frame in tab.audioFrames {
            webView.evaluateJavaScript(Self.hushCall, in: frame, in: .defaultClient) { _ in }
        }
    }

    // MARK: - Background DOM timer throttling

    func setFullTimerPace(_ on: Bool, for tab: BrowserTab) {
        guard tab.fullTimerPace != on else { return }
        if on {
            guard let preferences = tab.webView?.configuration.preferences else { return }
            tab.fullTimerPace = true
            tab.unthrottledPrefs = preferences
            let key = ObjectIdentifier(preferences)
            let next = (unthrottledPrefsCount[key] ?? 0) + 1
            unthrottledPrefsCount[key] = next
            if next == 1 { applyDOMTimerThrottling(false, to: preferences) }
        } else {
            tab.fullTimerPace = false
            guard let preferences = tab.unthrottledPrefs ?? tab.webView?.configuration.preferences else { return }
            tab.unthrottledPrefs = nil
            let key = ObjectIdentifier(preferences)
            let remaining = max(0, (unthrottledPrefsCount[key] ?? 1) - 1)
            if remaining == 0 {
                unthrottledPrefsCount.removeValue(forKey: key)
                applyDOMTimerThrottling(true, to: preferences)
            } else {
                unthrottledPrefsCount[key] = remaining
            }
        }
    }

    private func applyDOMTimerThrottling(_ enabled: Bool, to preferences: WKPreferences) {
        let selector = NSSelectorFromString("_setHiddenPageDOMTimerThrottlingEnabled:")
        guard preferences.responds(to: selector),
              let method = class_getMethodImplementation(type(of: preferences), selector) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(method, to: Setter.self)(preferences, selector, enabled)
    }

    // MARK: - Occlusion detection & App Nap keep-awake (calls & floating video)

    func settleKeepAwake(for tab: BrowserTab) {
        let needed = tab.videoFloating || tab.usingCamera || tab.usingMicrophone
        if needed {
            keepAwakeTabs.add(tab)
        } else {
            keepAwakeTabs.remove(tab)
        }
        settleActivity()

        guard let webView = tab.webView else { return }
        if needed {
            if !tab.pausedOcclusion, occlusionDetectionEnabled(webView) {
                setOcclusionDetection(webView, enabled: false)
                tab.pausedOcclusion = true
            }
        } else if tab.pausedOcclusion {
            tab.pausedOcclusion = false
            setOcclusionDetection(webView, enabled: true)
        }
    }

    private func settleActivity() {
        let needed = !keepAwakeTabs.allObjects.isEmpty
        if needed, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "Active video or media call"
            )
            let timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.settleActivity() }
            }
            timer.tolerance = 5
            activitySweep = timer
        } else if !needed, let token = activity {
            activity = nil
            activitySweep?.invalidate()
            activitySweep = nil
            ProcessInfo.processInfo.endActivity(token)
        }
    }

    private func occlusionDetectionEnabled(_ webView: WKWebView) -> Bool {
        let get = NSSelectorFromString("_windowOcclusionDetectionEnabled")
        guard webView.responds(to: get) else { return false }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(webView.method(for: get), to: Getter.self)(webView, get)
    }

    private func setOcclusionDetection(_ webView: WKWebView, enabled: Bool) {
        let set = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        guard webView.responds(to: set) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(webView.method(for: set), to: Setter.self)(webView, set, enabled)
    }

    // MARK: - Mini-player pause / resume & cleanup

    func pauseFromMiniPlayer(_ tab: BrowserTab) {
        guard tab.isPlayingAudio, let webView = tab.webView else { return }
        tab.miniPlayerPaused = true
        for frame in tab.audioFrames {
            webView.evaluateJavaScript(Self.stillCall, in: frame, in: .defaultClient) { _ in }
        }
        webView.evaluateJavaScript(Self.stillCall, in: nil, in: .defaultClient) { [weak tab, weak webView] result in
            MainActor.assumeIsolated {
                guard let tab, let webView, tab.webView === webView, tab.miniPlayerPaused else { return }
                let count = (try? result.get() as? Int) ?? 0
                // Only suspend if no DOM media element was paused (e.g. WebAudio / shadow DOM).
                if count == 0, tab.isPlayingAudio, !tab.miniPlayerSuspended {
                    tab.miniPlayerSuspended = true
                    webView.setAllMediaPlaybackSuspended(true) {}
                }
            }
        }
    }

    func resumeFromMiniPlayer(_ tab: BrowserTab) {
        guard tab.miniPlayerPaused, let webView = tab.webView else { return }
        tab.miniPlayerPaused = false
        if tab.miniPlayerSuspended {
            tab.miniPlayerSuspended = false
            webView.setAllMediaPlaybackSuspended(false) {}
        }
        for frame in tab.audioFrames {
            webView.evaluateJavaScript(Self.resumeCall, in: frame, in: .defaultClient) { _ in }
        }
        webView.evaluateJavaScript(Self.resumeCall, in: nil, in: .defaultClient) { _ in }
    }

    func releaseMiniPlayerPause(_ tab: BrowserTab) {
        tab.miniPlayerPaused = false
        guard tab.miniPlayerSuspended, let webView = tab.webView else { return }
        tab.miniPlayerSuspended = false
        webView.pauseAllMediaPlayback {
            webView.setAllMediaPlaybackSuspended(false) {}
        }
    }

    func pageNavigated(_ tab: BrowserTab) {
        tab.quietTimer?.invalidate()
        tab.quietTimer = nil
        tab.audioFrames = []
        tab.draftFrames = []
        tab.hasPlayingVideo = false
        tab.audioStartedAt = nil
        tab.lastHeard = nil
        releaseMiniPlayerPause(tab)
    }

    func teardown(_ tab: BrowserTab) {
        tab.quietTimer?.invalidate()
        tab.quietTimer = nil
        tab.timerPaceTask?.cancel()
        tab.timerPaceTask = nil
        setFullTimerPace(false, for: tab)
        tab.isPlayingAudio = false
        tab.audioStartedAt = nil
        tab.hasPlayingVideo = false
        tab.miniPlayerPaused = false
        tab.miniPlayerSuspended = false
        tab.audioFrames = []
        tab.draftFrames = []
        keepAwakeTabs.remove(tab)
        if tab.pausedOcclusion, let webView = tab.webView {
            tab.pausedOcclusion = false
            setOcclusionDetection(webView, enabled: true)
        }
        settleActivity()
    }
}

/// Receives media messages strictly from Hop's `.defaultClient` world.
final class MediaHandler: NSObject, WKScriptMessageHandler {
    private weak var browser: Browser?

    init(browser: Browser) { self.browser = browser }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let webView = message.webView,
              let browser = Browser.owning(webView) ?? browser,
              let tab = browser.allPages.first(where: { $0.webView === webView }),
              let body = message.body as? String else { return }
        switch body {
        case "video-playing" where message.frameInfo.isMainFrame:
            tab.hasPlayingVideo = true
        case "video-still" where message.frameInfo.isMainFrame:
            tab.hasPlayingVideo = false
        case "frame-plays" where !message.frameInfo.isMainFrame:
            tab.audioFrames.append(message.frameInfo)
            if tab.audioFrames.count > 8 { tab.audioFrames.removeFirst(tab.audioFrames.count - 8) }
        case "frame-draft" where !message.frameInfo.isMainFrame:
            tab.draftFrames.append(message.frameInfo)
            if tab.draftFrames.count > 8 { tab.draftFrames.removeFirst(tab.draftFrames.count - 8) }
        default:
            break
        }
    }
}
