import AppKit
import Foundation
import Testing
import WebKit
@testable import Hop

/// Runs `act` in the middle of a page's answer about unsent typing, whichever
/// of housekeeping's questions `act` waits for (the first is 1). What it does
/// is done by the time Hop hears the answer: no.
@MainActor
final class DraftQuestion: NSObject, WKScriptMessageHandler {
    private var asked = 0
    // Weak: the page holds on to this object, as its message handler.
    private weak var webView: WKWebView?
    private let act: (Int) -> Void

    init(in webView: WKWebView, act: @escaping (Int) -> Void) async throws {
        self.webView = webView
        self.act = act
        super.init()
        webView.configuration.userContentController.add(self, contentWorld: .defaultClient, name: "draftAsked")
        _ = try await webView.evaluateJavaScript("""
            window.__hopHasDraft = () => { webkit.messageHandlers.draftAsked.postMessage(''); return false }; 1
            """, in: nil, contentWorld: .defaultClient)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        asked += 1
        act(asked)
    }

    /// Waits until Hop has the answer to question `number` and has done what it
    /// does about it: a page answers in order, so once it has answered this too.
    func isAnswered(_ number: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while asked < number, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(asked >= number)
        // A page Hop has closed by now can't answer, which will do as well.
        _ = try? await webView?.evaluateJavaScript("1", in: nil, contentWorld: .defaultClient)
        try await Task.sleep(for: .milliseconds(50))
    }
}

extension AllTests {
    /// Phase B: warm-host pool, sleep/wake fidelity (KeptPicture/KeptSession/KeptPlace),
    /// session cookies, rolling state backups, duplicate tab, and P0/P1 performance wins.
    @MainActor @Suite(.serialized) struct TabStatePerformanceTests {
        init() { _ = Scratch.folder }

        private func makePage(_ html: String, scripts: [WKUserScript] = [], base: String = "https://state.example.test/") async throws -> WKWebView {
            let config = WKWebViewConfiguration.forTests
            let controller = WKUserContentController()
            scripts.forEach(controller.addUserScript)
            config.userContentController = controller
            let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
            try await PageLoader.load(html, base: base, in: webView)
            return webView
        }

        @Test func sessionCookiesFilterAndAntiStaleRotation() throws {
            let session = try #require(HTTPCookie(properties: [
                .name: "sid", .value: "old", .domain: ".example.com", .path: "/", .secure: "TRUE",
            ]))
            let persistent = try #require(HTTPCookie(properties: [
                .name: "pref", .value: "1", .domain: "example.com", .path: "/",
                .expires: Date.now.addingTimeInterval(3600),
            ]))
            let partitioned = try #require(HTTPCookie(properties: [
                .name: "part", .value: "x", .domain: "example.com", .path: "/",
                HTTPCookiePropertyKey("StoragePartition"): "https://top.example",
            ]))
            let other = try #require(HTTPCookie(properties: [
                .name: "other", .value: "ok", .domain: "other.org", .path: "/",
            ]))

            let kept = SavedCookies.keeping([session, persistent, partitioned, other])
            #expect(kept.cookies.map(\.name) == ["sid", "other"])

            // Fresh within 14 days, expired past 14 days.
            #expect(kept.fresh(at: .now).count == 2)
            #expect(kept.fresh(at: .now.addingTimeInterval(SavedCookies.keepFor + 60)).isEmpty)

            // Anti-stale-rotation: a present cookie on sub.example.com /app blocks stale .example.com / sid.
            let rotated = try #require(HTTPCookie(properties: [
                .name: "sid", .value: "new", .domain: "sub.example.com", .path: "/app",
            ]))
            let missing = SavedCookies.missing([session, other], from: [rotated])
            #expect(missing.map(\.name) == ["other"])

            // Secure atomic 0o600 write & backup exclusion.
            let file = Scratch.folder.appendingPathComponent("test-session-cookies.json")
            defer { try? FileManager.default.removeItem(at: file) }
            #expect(SessionCookies.write(kept, to: file))
            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            #expect((attrs[.posixPermissions] as? Int) == 0o600)
            let values = try file.resourceValues(forKeys: [.isExcludedFromBackupKey])
            #expect(values.isExcludedFromBackup == true)
        }

        @Test func keptPictureDiskAndPrivateIsolation() {
            let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
            var diskPath: String?
            do {
                let onDisk = KeptPicture(jpeg, size: CGSize(width: 400, height: 300), inMemory: false)
                #expect(onDisk.isOnDisk)
                diskPath = onDisk.path
                #expect(diskPath != nil)
                #expect(onDisk.bytes == jpeg)
            }
            if let diskPath {
                #expect(!FileManager.default.fileExists(atPath: diskPath))
            }

            let privatePic = KeptPicture(jpeg, size: CGSize(width: 400, height: 300), inMemory: true)
            #expect(!privatePic.isOnDisk)
            #expect(privatePic.path == nil)
            #expect(privatePic.bytes == jpeg)
        }

        /// The picture that covers a waking page is as sharp and as large as
        /// the page was, in its colors.
        @Test func keptPictureIsTheWholePageAtFullSharpness() async throws {
            let webView = try await makePage("<!doctype html><body style='margin:0;background:#20a040'>")
            defer { webView.closePage() }
            let window = NSWindow(contentRect: webView.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = webView
            let configuration = WKSnapshotConfiguration()
            configuration.rect = webView.bounds
            configuration.afterScreenUpdates = false
            let page = try await webView.takeSnapshot(configuration: configuration)
            let pixels = try #require(page.cgImage(forProposedRect: nil, context: nil, hints: nil))

            let kept = try #require(await KeptPicture.capture(from: webView, inMemory: true))
            let image = try #require(kept.image)
            let rep = try #require(image.representations.first as? NSBitmapImageRep)
            #expect(kept.size == webView.bounds.size)
            #expect(image.size == webView.bounds.size)
            #expect((rep.pixelsWide, rep.pixelsHigh) == (pixels.width, pixels.height))
            func middle(_ rep: NSBitmapImageRep) throws -> NSColor {
                try #require(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB))
            }
            let (was, now) = try (middle(NSBitmapImageRep(cgImage: pixels)), middle(rep))
            #expect(abs(was.redComponent - now.redComponent) < 0.03)
            #expect(abs(was.greenComponent - now.greenComponent) < 0.03)
            #expect(abs(was.blueComponent - now.blueComponent) < 0.03)
        }

        @Test func keptSessionAndKeptPlaceRoundTripInWebView() async throws {
            let tabID = UUID()
            defer {
                KeptSession.clear(for: tabID)
                KeptPlace.clear(for: tabID)
            }

            let html = """
                <!doctype html><html><body style="margin:0">
                <div id="scroller" style="width:700px;height:500px;overflow:auto;">
                  <div style="height:2400px;">Long content</div>
                </div>
                </body></html>
                """
            let first = try await makePage(html)
            defer { first.closePage() }
            _ = try await first.evaluateJavaScript("""
                sessionStorage.setItem('draftStep', 'checkout-2');
                document.getElementById('scroller').scrollTop = 420;
                0;
                """, in: nil, contentWorld: .defaultClient)

            // Private capture yields nil; normal capture succeeds.
            #expect(await KeptSession.capture(from: first, isPrivate: true) == nil)
            let capturedSession = try #require(await KeptSession.capture(from: first, isPrivate: false))
            let capturedPlace = try #require(await KeptPlace.capture(from: first))
            KeptSession.remember(capturedSession, for: tabID, keeping: [tabID])
            KeptPlace.remember(capturedPlace, for: tabID, keeping: [tabID])

            let scripts = [KeptSession.restoreScript(for: tabID), KeptPlace.restoreScript(for: tabID)].compactMap { $0 }
            #expect(scripts.count == 2)

            let woken = try await makePage(html, scripts: scripts)
            defer { woken.closePage() }
            var restoredTop: Double?
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline {
                restoredTop = try await woken.evaluateJavaScript("document.getElementById('scroller').scrollTop",
                                                                 in: nil, contentWorld: .defaultClient) as? Double
                if restoredTop == 420 { break }
                try await Task.sleep(for: .milliseconds(25))
            }

            let restoredValue = try await woken.evaluateJavaScript("sessionStorage.getItem('draftStep')",
                                                                   in: nil, contentWorld: .defaultClient) as? String
            #expect(restoredValue == "checkout-2")
            #expect(restoredTop == 420)

            // Committed clears one-shot kept state.
            #expect(KeptSession.committed(for: tabID, url: URL(string: "https://state.example.test/")))
            #expect(KeptPlace.committed(for: tabID, url: URL(string: "https://state.example.test/")))
            #expect(!KeptSession.hasKept(for: tabID))
            #expect(!KeptPlace.hasKept(for: tabID))
        }

        @Test func rollingStateBackupsAndPreShrinkRecovery() throws {
            let browser = Scratch.browser()
            let t1 = browser.newTab(URL(string: "https://one.example/")!)
            t1.title = "Keep Me"
            browser.saveNow()

            // Second save creates state.backup.json.
            let t2 = browser.newTab(URL(string: "https://two.example/")!)
            t2.title = "Second"
            browser.saveNow()
            #expect(FileManager.default.fileExists(atPath: Store.stateBackupURL.path))

            // Corrupt state.json -> Browser.load() recovers automatically from state.backup.json.
            try Data("{corrupt json".utf8).write(to: Store.stateURL, options: .atomic)
            let recovered = Browser.load()
            #expect(recovered.tabs.values.contains { $0.url?.absoluteString == "https://one.example/" })

            // Missing state.json -> Browser.load() also recovers from state.backup.json.
            try? FileManager.default.removeItem(at: Store.stateURL)
            let recoveredMissing = Browser.load()
            #expect(recoveredMissing.tabs.values.contains { $0.url?.absoluteString == "https://one.example/" })

            // Pre-shrink protection: rotating when previous file > 4 KB and incoming < 50% writes state.pre-shrink.json,
            // and normal rotation removes pre-shrink snapshots older than 7 days.
            let dir = Scratch.folder.appendingPathComponent("shrink-test-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let file = dir.appendingPathComponent("state.json")
            let preShrink = dir.appendingPathComponent("state.pre-shrink.json")
            try Data(repeating: 0x41, count: 6000).write(to: file)
            let t0 = Date.now
            Store.rotateStateBackups(at: file, incomingSize: 500, now: t0)
            #expect(FileManager.default.fileExists(atPath: preShrink.path))
            #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("state.backup.json").path))
            // 8 days later, a normal save ages out state.pre-shrink.json.
            Store.rotateStateBackups(at: file, incomingSize: 5800, now: t0.addingTimeInterval(8 * 24 * 3600))
            #expect(!FileManager.default.fileExists(atPath: preShrink.path))
        }

        @Test func duplicateTabAndSmartHousekeepingProtections() async throws {
            let browser = Scratch.browser()
            let fav = browser.newTab(URL(string: "https://fav.example/")!)
            browser.addToFavorites(fav)
            let pinnedActive = browser.newTab(URL(string: "https://pin-here.example/")!)
            browser.togglePin(pinnedActive)
            let todayTab = browser.newTab(URL(string: "https://today.example/")!)
            todayTab.title = "Today Page"

            // Duplicate copies title, URL, and places the sibling right after todayTab.
            let dup = try #require(browser.duplicate(todayTab))
            #expect(dup.url == todayTab.url)
            #expect(dup.title == "Today Page")
            #expect(browser.currentSpace.today.firstIndex(of: dup.id) == (browser.currentSpace.today.firstIndex(of: todayTab.id) ?? -99) + 1)

            // Another space's pinned tab SHOULD sleep under housekeeping; active-space Favorites & Pinned stay awake!
            let otherSpace = browser.createSpace(name: "Other", tint: .green, profileID: browser.currentSpace.profileID)
            let pinnedOther = browser.newTab(URL(string: "https://pin-other.example/")!, in: otherSpace, select: false)
            browser.togglePin(pinnedOther)
            browser.switchToSpace(browser.spaces[0])
            browser.select(dup) // dup is visible; fav, pinnedActive, todayTab, pinnedOther are off-screen

            // Set showingDialog on todayTab to verify dialog protection.
            todayTab.showingDialog = true
            #expect(todayTab.keepsPage)

            let old = Date.now.addingTimeInterval(-7200)
            fav.lastActive = old
            pinnedActive.lastActive = old
            todayTab.lastActive = old
            pinnedOther.lastActive = old

            browser.runHousekeeping(now: .now, sleepOverride: 60)
            for _ in 0..<80 where pinnedOther.isAwake {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(fav.isAwake)
            #expect(pinnedActive.isAwake)
            #expect(todayTab.isAwake) // protected by showingDialog
            #expect(!pinnedOther.isAwake) // other-space pin slept cleanly

            // Clearing showingDialog lets todayTab sleep too.
            todayTab.showingDialog = false
            browser.runHousekeeping(now: .now, sleepOverride: 60)
            for _ in 0..<80 where todayTab.isAwake {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(!todayTab.isAwake)
        }

        /// A tab that opened its page, went out of sight and hasn't been used since.
        private func idleTab(_ url: String, in browser: Browser) async throws -> (BrowserTab, WKWebView) {
            let tab = browser.newTab(URL(string: url)!)
            let webView = try #require(tab.webView)
            for _ in 0..<200 where webView.url == nil || webView.isLoading {
                try await Task.sleep(for: .milliseconds(25))
            }
            try #require(webView.url != nil && !webView.isLoading)
            return (tab, webView)
        }

        /// Using a tab in the moment housekeeping waits for its page to say
        /// whether something is typed into it keeps the tab, and its page: a
        /// click, a visit that's over by the time the page answers, or a pin.
        @Test(arguments: ["archive", "low memory", "sleep", "last look before sleep"], ["click", "visit", "pin"])
        func aTabUsedWhileItsPageIsAskedStays(_ moment: String, _ use: String) async throws {
            // Pinned tabs may sleep when memory is critical.
            if moment == "low memory", use == "pin" { return }
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            browser.settings.archiveAfter = .twelveHours
            let (tab, webView) = try await idleTab("about:blank#idle", in: browser)
            let front = browser.newTab(URL(string: "about:blank#front")!)
            tab.lastActive = .now.addingTimeInterval(moment == "archive" ? -13 * 3600 : -7200)
            let moments = moment == "last look before sleep" ? 3 : 1
            let question = try await DraftQuestion(in: webView) {
                guard $0 == moments else { return }
                if use == "pin" { return browser.togglePin(tab) }
                browser.select(tab)
                if use == "visit" { browser.select(front) }
            }

            switch moment {
            case "archive":
                browser.settings.sleepAfter = .never
                browser.runHousekeeping()
            case "low memory": browser.runHousekeeping(sleepOverride: 0, bypassMediaGrace: true, lowMemory: true)
            default: browser.runHousekeeping(sleepOverride: 60)
            }
            try await question.isAnswered(moments)
            #expect(browser.selectedTab === (use == "click" ? tab : front))
            #expect(browser.tabs[tab.id] === tab)
            #expect(tab.webView === webView)
        }

        @Test func favoritesAndPinsSleepOnlyWhenMemoryIsCritical() async throws {
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            let (favorite, _) = try await idleTab("about:blank#favorite", in: browser)
            browser.addToFavorites(favorite)
            let (pinned, _) = try await idleTab("about:blank#pinned", in: browser)
            browser.togglePin(pinned)
            let (drafted, draftedView) = try await idleTab("about:blank#drafted", in: browser)
            browser.togglePin(drafted)
            _ = try await draftedView.evaluateJavaScript("window.__hopHasDraft = () => true; 1", in: nil, contentWorld: .defaultClient)
            let (today, _) = try await idleTab("about:blank#today", in: browser)
            let front = browser.newTab(URL(string: "about:blank#front")!)
            for tab in [favorite, pinned, drafted, today] { tab.lastActive = .now.addingTimeInterval(-7200) }

            // macOS's first warning leaves them alone.
            browser.runHousekeeping(sleepOverride: 5 * 60, lowMemory: true)
            for _ in 0..<200 where today.isAwake { try await Task.sleep(for: .milliseconds(25)) }
            #expect(!today.isAwake)
            #expect(favorite.isAwake)
            #expect(pinned.isAwake)

            browser.runHousekeeping(sleepOverride: 0, bypassMediaGrace: true, lowMemory: true)
            for _ in 0..<200 where favorite.isAwake || pinned.isAwake { try await Task.sleep(for: .milliseconds(25)) }
            #expect(!favorite.isAwake)
            #expect(!pinned.isAwake)
            // Something typed and not sent still keeps a page, and so does being in front.
            #expect(drafted.isAwake)
            #expect(front.isAwake)
            // Asleep, not closed: they're where they were.
            #expect(browser.currentSpace.favorites == [favorite.id])
            #expect(browser.currentSpace.pinned.tabIDs.contains(pinned.id))
        }

        @Test func formsFastPathSkipsLayoutOnPagesWithoutPasswordInputs() async throws {
            let webView = try await makePage("""
                <!doctype html><html><body>
                <input id="txt" type="text" value="hello">
                <button id="btn">Click</button>
                </body></html>
                """, scripts: [Forms.script])

            // Instrument Element.prototype.getBoundingClientRect in `.defaultClient` world.
            let rectCalls = try await webView.evaluateJavaScript("""
                (function () {
                  var count = 0;
                  var orig = Element.prototype.getBoundingClientRect;
                  Element.prototype.getBoundingClientRect = function () {
                    count++;
                    return orig.apply(this, arguments);
                  };
                  var txt = document.getElementById('txt');
                  var btn = document.getElementById('btn');
                  txt.dispatchEvent(new FocusEvent('focusin', { bubbles: true }));
                  txt.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true }));
                  btn.dispatchEvent(new MouseEvent('click', { bubbles: true }));
                  txt.dispatchEvent(new FocusEvent('focusout', { bubbles: true }));
                  return count;
                })()
                """, in: nil, contentWorld: .defaultClient) as? Int
            #expect(rectCalls == 0)
        }

        @Test func blockerHashIdentifierAndTintMenuDotCacheAndDirtyInteractionState() throws {
            let a = Blocker.identifier(for: Data("rules-v1".utf8))
            let b = Blocker.identifier(for: Data("rules-v1".utf8))
            let c = Blocker.identifier(for: Data("rules-v2".utf8))
            #expect(a == b)
            #expect(a != c)
            #expect(a.hasPrefix("hop-blocker-"))

            // SpaceTint.menuDotImage returns the exact cached NSImage instance.
            #expect(SpaceTint.blue.menuDotImage === SpaceTint.blue.menuDotImage)

            // Dirty-flagged interactionState capture enters the webView branch and clears the dirty bit.
            let browser = Scratch.browser()
            let tab = browser.newTab(URL(string: "about:blank#dirty"))
            try #require(tab.webView != nil)
            tab.interactionState = Data([1, 2, 3])
            tab.interactionStateDirty = false
            let clean = tab.snapshotRecord(forcingInteractionState: false)
            #expect(clean.interactionState == Data([1, 2, 3]))
            #expect(!tab.interactionStateDirty)

            tab.interactionStateDirty = true
            _ = tab.snapshotRecord(forcingInteractionState: false)
            #expect(!tab.interactionStateDirty)
        }

        @Test func glassPanesCutsHoleForSingleOpaqueHostAndGoesWholeForSplit() {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            let root = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))
            root.wantsLayer = true
            window.contentView = root

            let glass = GlassPanes(frame: root.bounds)
            glass.wantsLayer = true
            root.addSubview(glass)

            let host1 = WebHost(frame: NSRect(x: 240, y: 120, width: 752, height: 500))
            let web1 = WKWebView(frame: host1.bounds, configuration: .forTests)
            host1.addSubview(web1)
            root.addSubview(host1)
            root.layoutSubtreeIfNeeded()

            // Single opaque host with asymmetric vertical insets -> verify flipped coords + 16pt inset.
            // Unflipped root height 700, host y=120 h=500 -> top gap is 80pt, bottom gap is 120pt.
            // In flipped GlassPanes coords, hole.minY should be 80 + 16 = 96.
            glass.cutNowForTests()
            let hole = glass.hole
            #expect(hole != nil)
            if let hole {
                #expect(abs(hole.minX - (240 + GlassPanes.inset)) < 1)
                #expect(abs(hole.minY - (80 + GlassPanes.inset)) < 1)
                #expect(abs(hole.width - (752 - GlassPanes.inset * 2)) < 1)
                #expect(abs(hole.height - (500 - GlassPanes.inset * 2)) < 1)
            }

            // Two visible hosts (Split View) -> glass goes whole (hole == nil).
            let host2 = WebHost(frame: NSRect(x: 620, y: 120, width: 372, height: 500))
            let web2 = WKWebView(frame: host2.bounds, configuration: .forTests)
            host2.addSubview(web2)
            root.addSubview(host2)
            glass.cutNowForTests()
            #expect(glass.hole == nil)
        }

        @Test func asyncHistoryStoreSurvivesQuitBeforeLoadAndMergesEdits() async throws {
            let profileID = UUID()
            let file = Store.historyURL(profileID)
            defer { try? FileManager.default.removeItem(at: file) }

            let oldURL = URL(string: "https://old.example/page")!
            let midURL = URL(string: "https://mid.example/page")!
            let removeURL = URL(string: "https://remove.example/page")!
            let liveURL = URL(string: "https://live.example/page")!
            let tOld = Date.now.addingTimeInterval(-3600)
            let tMid = Date.now.addingTimeInterval(-60)
            let seed = [
                HistoryEntry(url: oldURL, title: "Old", lastVisit: tOld, visits: 3),
                HistoryEntry(url: midURL, title: "Mid", lastVisit: tMid, visits: 2),
                HistoryEntry(url: removeURL, title: "Remove Me", lastVisit: tOld, visits: 1),
            ]
            Store.saveNow(seed, to: file)

            // 1) Quitting immediately before async load completes must NOT erase on-disk history.
            let quickQuit = HistoryStore(profileID: profileID, persistent: true, asyncLoad: true)
            quickQuit.saveNow()
            let reloaded = HistoryStore(profileID: profileID, persistent: true, asyncLoad: false)
            #expect(reloaded.recent().count == 3)

            // 2) Record + remove + clear(since:) while async load is in flight merges accurately.
            let concurrent = HistoryStore(profileID: profileID, persistent: true, asyncLoad: true)
            concurrent.remove(removeURL)
            concurrent.clear(since: Date.now.addingTimeInterval(-300))
            concurrent.record(liveURL, title: "Live")
            await concurrent.waitForLoad()
            let urls = Set(concurrent.recent().map(\.url))
            #expect(urls.contains(oldURL))
            #expect(!urls.contains(midURL))
            #expect(!urls.contains(removeURL))
            #expect(urls.contains(liveURL))

            // 3) clear(since: nil) during async load drops disk entries, keeps visits recorded after clear.
            let clearedStore = HistoryStore(profileID: profileID, persistent: true, asyncLoad: true)
            clearedStore.clear(since: nil)
            clearedStore.record(liveURL, title: "After Clear")
            await clearedStore.waitForLoad()
            #expect(clearedStore.recent().map(\.url) == [liveURL])
        }

        @Test func pendingWakeStatePreservedAcrossSnapshotDuplicateAndResleep() throws {
            let browser = Scratch.browser()
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            browser.window = window

            let savedState = Data([0xDE, 0xAD, 0xBE, 0xEF])
            let tab = BrowserTab(spaceID: browser.currentSpaceID,
                                 url: URL(string: "https://pending.example/"),
                                 title: "Pending",
                                 interactionState: savedState)
            browser.tabs[tab.id] = tab
            browser.currentSpace.today.append(tab.id)

            // Wake defers loading via `whenInWindow` because `window != nil` and view isn't mounted yet.
            browser.wake(tab)
            #expect(tab.webView != nil)
            #expect(tab.pendingWakeState == savedState)

            // Snapshot & duplicate before load must preserve savedState instead of empty webView state.
            #expect(tab.snapshotRecord(forcingInteractionState: true).interactionState == savedState)
            let dup = try #require(browser.duplicate(tab))
            #expect(dup.pendingWakeState == savedState)

            // Re-sleeping before load finishes must restore savedState onto tab.interactionState.
            browser.sleep(tab, keepingState: true)
            #expect(tab.interactionState == savedState)
            #expect(tab.pendingWakeState == nil)
        }

        @Test func keptStateIsolatedAcrossWindowsAndClearedOnPrivateClose() {
            let winA = UUID()
            let winB = UUID()
            let sharedPinID = UUID()
            defer {
                KeptSession.clearAll(in: winA)
                KeptSession.clearAll(in: winB)
                KeptPlace.clearAll(in: winA)
                KeptPlace.clearAll(in: winB)
            }

            KeptSession.remember("[\"https://a.test\",[[\"k\",\"a\"]]]", for: sharedPinID, in: winA, keeping: [sharedPinID])
            KeptPlace.remember("[\"https://a.test/\",\"#s\",\"\",100,0]", for: sharedPinID, in: winA, keeping: [sharedPinID])
            KeptSession.remember("[\"https://b.test\",[[\"k\",\"b\"]]]", for: sharedPinID, in: winB, keeping: [sharedPinID])
            KeptPlace.remember("[\"https://b.test/\",\"#s\",\"\",200,0]", for: sharedPinID, in: winB, keeping: [sharedPinID])

            // Pruning winA with an empty open set must NOT touch winB's entries.
            KeptSession.remember(nil, for: sharedPinID, in: winA, keeping: [])
            KeptPlace.remember(nil, for: sharedPinID, in: winA, keeping: [])
            #expect(!KeptSession.hasKept(for: sharedPinID, in: winA))
            #expect(!KeptPlace.hasKept(for: sharedPinID, in: winA))
            #expect(KeptSession.hasKept(for: sharedPinID, in: winB))
            #expect(KeptPlace.hasKept(for: sharedPinID, in: winB))

            // Private window closeEverything clears KeptPlace & wakePicture.
            let priv = Browser.makePrivate(settings: AppSettings())
            let t = priv.newTab(URL(string: "https://secret.example/")!)
            t.wakePicture = KeptPicture(Data([0xFF, 0xD8, 0xFF, 0xD9]), size: CGSize(width: 10, height: 10), inMemory: true)
            KeptPlace.remember("[\"https://secret.example/\",\"#s\",\"\",50,0]", for: t.id, in: priv.windowID, keeping: [t.id])
            #expect(KeptPlace.hasKept(for: t.id, in: priv.windowID))
            priv.closeEverything()
            #expect(!KeptPlace.hasKept(for: t.id, in: priv.windowID))
            #expect(t.wakePicture == nil)
        }

        @Test func commandBarModelCacheInvalidatesOnTitleAndHistoryChange() {
            let browser = Scratch.browser()
            let t = browser.newTab(URL(string: "https://alpha.example/")!)
            t.title = "Alpha One"
            let model = CommandBarModel(typed: "alpha")

            let first = model.items(in: browser, mode: .newTab)
            #expect(first.contains { $0.title == "Alpha One" })

            // Mutate tab title with identical tab count -> cache must invalidate.
            t.title = "Alpha Renamed"
            let second = model.items(in: browser, mode: .newTab)
            #expect(second.contains { $0.title == "Alpha Renamed" })

            // Record matching history entry -> cache must invalidate via history revision.
            browser.history(for: browser.currentSpace.profileID).record(URL(string: "https://alpha-docs.example/")!, title: "Alpha Docs")
            let third = model.items(in: browser, mode: .newTab)
            #expect(third.contains { $0.title == "Alpha Docs" })
        }
    }
}
