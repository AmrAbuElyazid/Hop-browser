// Adapted from Search (https://github.com/driceroland/Search), Shield.swift and YouTubeAds.swift.
// Copyright (c) 2026 Office Commun. MIT License; see THIRD_PARTY_NOTICES.md.

import WebKit

/// The ad and tracker blocker: a short list of third parties whose only job
/// is to watch or sell, the few page slots that are reliably an ad, and
/// YouTube's ad requests. Compiled once at launch into a WebKit content rule
/// list, which WebKit enforces itself before a request is made, so it costs
/// nothing while pages run. Nothing is downloaded: the list is in the app.
@MainActor
final class Blocker {
    static let shared = Blocker()

    private(set) var list: WKContentRuleList?
    /// Why it isn't blocking, if compiling failed.
    private(set) var trouble: String?
    /// Controllers that asked before the list was ready, and whether they want it.
    private var waiting: [(controller: WeakController, on: Bool)] = []
    /// Whether each page's controller has the list, so following a link on
    /// the same terms doesn't take it out and put it back.
    private let holding = NSMapTable<WKUserContentController, NSNumber>.weakToStrongObjects()
    /// Per-tab one-shot wake scripts (KeptSession / KeptPlace) preserved across
    /// `removeAllUserScripts()` until cleared on `didCommit`.
    private let wakeScripts = NSMapTable<WKUserContentController, NSArray>.weakToStrongObjects()

    final class WeakController {
        weak var value: WKUserContentController?
        init(_ value: WKUserContentController) { self.value = value }
    }

    func setWakeScripts(_ scripts: [WKUserScript], on controller: WKUserContentController) {
        if scripts.isEmpty {
            wakeScripts.removeObject(forKey: controller)
        } else {
            wakeScripts.setObject(scripts as NSArray, forKey: controller)
        }
        rebuildScripts(on: controller, on: holding.object(forKey: controller)?.boolValue)
    }

    private func rebuildScripts(on controller: WKUserContentController, on: Bool?) {
        controller.removeAllUserScripts()
        WebFactory.standardScripts.forEach(controller.addUserScript)
        if on == true {
            controller.addUserScript(Self.youTubeSkipper)
        }
        if let extra = wakeScripts.object(forKey: controller) as? [WKUserScript] {
            extra.forEach(controller.addUserScript)
        }
    }

    /// Before a page loads: the list (and YouTube's ad skipper) on or off
    /// for where it's going. Done at the navigation, so "off for this site"
    /// holds for the whole page, not the second half of it.
    func tune(_ controller: WKUserContentController, on: Bool) {
        guard let list else {
            waiting.removeAll { $0.controller.value == nil || $0.controller.value === controller }
            waiting.append((WeakController(controller), on))
            return
        }
        if holding.object(forKey: controller)?.boolValue == on { return }
        controller.remove(list)
        if on { controller.add(list) }
        rebuildScripts(on: controller, on: on)
        holding.setObject(NSNumber(value: on), forKey: controller)
    }

    #if DEBUG
    func isOn(_ controller: WKUserContentController) -> Bool { holding.object(forKey: controller)?.boolValue ?? false }
    #endif

    /// Just the rules, for a view that shows a page's copy (Reader).
    func applyRules(to controller: WKUserContentController) {
        if let list { controller.add(list) }
    }

    func compile() {
        guard list == nil else { return }
        trouble = nil
        guard let data = try? JSONSerialization.data(withJSONObject: Self.rules),
              let json = String(data: data, encoding: .utf8),
              let store = WKContentRuleListStore.default()
        else {
            trouble = "Couldn't build the block list"
            return
        }
        // Clean up any rule list left under the old pre-rename identifier.
        store.removeContentRuleList(forIdentifier: "ark-blocker") { _ in }
        store.compileContentRuleList(forIdentifier: "hop-blocker", encodedContentRuleList: json) { [weak self] compiled, error in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard let compiled else {
                    self.trouble = error?.localizedDescription ?? "Compiling the block list failed"
                    return
                }
                self.list = compiled
                // Pages that opened while it compiled get it now.
                let pending = self.waiting
                self.waiting = []
                for entry in pending {
                    if let controller = entry.controller.value { self.tune(controller, on: entry.on) }
                }
            }
        }
    }

    // MARK: - The rules

    /// Third parties whose only job is to watch or to sell. A site's own
    /// requests are never touched.
    static let unwanted = [
        "doubleclick.net", "googlesyndication.com", "googleadservices.com",
        "googletagservices.com", "google-analytics.com", "googletagmanager.com",
        "adservice.google.com", "amazon-adsystem.com", "adnxs.com", "adsrvr.org",
        "criteo.com", "criteo.net", "taboola.com", "outbrain.com",
        "rubiconproject.com", "pubmatic.com", "openx.net", "casalemedia.com",
        "smartadserver.com", "sharethrough.com", "indexww.com", "bidswitch.net",
        "33across.com", "teads.tv", "moatads.com", "adroll.com",
        "scorecardresearch.com", "quantserve.com", "chartbeat.com",
        "hotjar.com", "mouseflow.com", "fullstory.com", "clarity.ms",
        "mixpanel.com", "amplitude.com", "segment.com", "segment.io",
        "branch.io", "appsflyer.com", "adjust.com", "analytics.tiktok.com",
        "connect.facebook.net", "ads-twitter.com", "analytics.twitter.com",
    ]

    /// Page slots that are reliably an ad and nothing else, kept short: a
    /// generous cosmetic list is how a blocker starts eating the page.
    static let slots = [
        ".adsbygoogle", "ins.adsbygoogle", "[id^=\"google_ads_\"]",
        "[id^=\"div-gpt-ad\"]", "[id^=\"taboola-\"]", "#taboola-below-article",
        "iframe[src*=\"doubleclick.net\"]", "iframe[src*=\"googlesyndication\"]",
        "iframe[src*=\"amazon-adsystem\"]",
        ".ad-slot", ".ad-slot-container", ".top-banner-ad-container",
        ".ad-leaderboard", ".ad-billboard", ".ad-giga", ".ad-mpu", ".ad-mrec",
        ".ad-unit", ".adunit", ".adslot", ".dfp-ad", ".gpt-ad", ".w_ad",
    ]

    /// Names too plain to hide everywhere, hidden only where they're ads.
    static let slotsBySite: [(sites: [String], selector: String)] = [
        (["*as.com", "*elpais.com"], ".ad"),
        (["*theguardian.com"], ".top-fronts-banner-ad-container"),
        (["*independent.co.uk", "*the-independent.com"], "#billboard-wrapper"),
        (["*cnn.com"], ".ad-slot-header__wrapper"),
    ]

    /// Where YouTube's player reports and fetches ads, never the video.
    static let youTubePaths = [
        "/api/stats/ads", "/pagead/", "/ptracking", "/get_midroll_info",
        "/youtubei/v1/player/ad_break", "/pcs/activeview",
    ]

    static func networkFilter(for domain: String) -> String {
        "^https?://([^/]+\\.)?\(domain.replacingOccurrences(of: ".", with: "\\."))[:/]"
    }

    static var rules: [[String: Any]] {
        var rules: [[String: Any]] = unwanted.map {
            ["trigger": ["url-filter": networkFilter(for: $0), "load-type": ["third-party"]], "action": ["type": "block"]]
        }
        rules.append(["trigger": ["url-filter": ".*"],
                      "action": ["type": "css-display-none", "selector": slots.joined(separator: ", ")]])
        rules += slotsBySite.map {
            ["trigger": ["url-filter": ".*", "if-domain": $0.sites],
             "action": ["type": "css-display-none", "selector": $0.selector]]
        }
        rules += youTubePaths.map {
            ["trigger": ["url-filter": "^https?://([^/]+\\.)?youtube\\.com" + $0.replacingOccurrences(of: ".", with: "\\.")],
             "action": ["type": "block"]]
        }
        rules.append(["trigger": ["url-filter": "^https?://([^/]+\\.)?youtube\\.com/api/stats/qoe\\?.*adformat="],
                      "action": ["type": "block"]])
        // Google's ad paths and video-ad kit, only on YouTube's pages: other
        // sites' players may need the kit to play at all.
        for filter in ["^https?://([^/]+\\.)?google\\.com/pagead/", "^https?://imasdk\\.googleapis\\.com/"] {
            rules.append(["trigger": ["url-filter": filter, "if-domain": ["*youtube.com", "*youtube-nocookie.com"]],
                          "action": ["type": "block"]])
        }
        return rules
    }

    /// An ad that plays all the same on YouTube goes by muted, and the video's
    /// sound comes back the moment it's over. Never speeds up to 16× or seeks:
    /// YouTube times pre-rolls (<40% duration) to trigger its ad-blocker wall.
    /// Runs in Hop's own script world, which pages can't see, and does nothing
    /// outside YouTube's hosts.
    static let youTubeSkipper = WKUserScript(source: """
        (function () {
          'use strict';
          var hosts = ['youtube.com', 'www.youtube.com', 'm.youtube.com', 'music.youtube.com',
                       'youtube-nocookie.com', 'www.youtube-nocookie.com'];
          if (hosts.indexOf(location.hostname) < 0) return;
          var held = new WeakMap();
          function look(event) {
            var video = event.target;
            if (!(video instanceof HTMLVideoElement)) return;
            var player = video.closest('.html5-video-player');
            var ad = !!player && player.classList.contains('ad-showing');
            var was = held.get(video);
            try {
              if (ad) {
                if (!was) {
                  was = { muted: video.muted };
                  held.set(video, was);
                  video.muted = true;
                }
              } else if (was) {
                held.delete(video);
                video.muted = was.muted;
              }
            } catch (e) {}
          }
          ['playing', 'timeupdate', 'durationchange', 'emptied'].forEach(function (type) {
            document.addEventListener(type, look, true);
          });
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient)
}
