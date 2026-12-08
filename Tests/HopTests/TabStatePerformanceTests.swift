import AppKit
import Foundation
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// Phase B: warm-host pool, sleep/wake fidelity (KeptPicture/KeptSession/KeptPlace),
    /// session cookies, rolling state backups, duplicate tab, and P0/P1 performance wins.
    @MainActor @Suite(.serialized) struct TabStatePerformanceTests {
        init() { _ = Scratch.folder }

        private final class LoadWaiter: NSObject, WKNavigationDelegate {
            var continuation: CheckedContinuation<Void, Never>?
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
                continuation?.resume()
                continuation = nil
            }
        }

        private func makePage(_ html: String, scripts: [WKUserScript] = [], base: String = "https://state.example.test/") async -> (WKWebView, LoadWaiter) {
            let config = WKWebViewConfiguration.forTests
            let controller = WKUserContentController()
            scripts.forEach(controller.addUserScript)
            config.userContentController = controller
            let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
            let waiter = LoadWaiter()
            webView.navigationDelegate = waiter
            await withCheckedContinuation { continuation in
                waiter.continuation = continuation
                webView.loadHTMLString(html, baseURL: URL(string: base))
            }
            return (webView, waiter)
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
            let (first, waiter1) = await makePage(html)
            _ = waiter1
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

            let (woken, waiter2) = await makePage(html, scripts: scripts)
            _ = waiter2
            try await Task.sleep(for: .milliseconds(200))

            let restoredValue = try await woken.evaluateJavaScript("sessionStorage.getItem('draftStep')",
                                                                   in: nil, contentWorld: .defaultClient) as? String
            #expect(restoredValue == "checkout-2")
            let restoredTop = try await woken.evaluateJavaScript("document.getElementById('scroller').scrollTop",
                                                                 in: nil, contentWorld: .defaultClient) as? Double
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

            // Pre-shrink protection: rotating when previous file > 4 KB and incoming < 50% writes state.pre-shrink.json.
            let dir = Scratch.folder.appendingPathComponent("shrink-test-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let file = dir.appendingPathComponent("state.json")
            try Data(repeating: 0x41, count: 6000).write(to: file)
            Store.rotateStateBackups(at: file, incomingSize: 500)
            #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("state.pre-shrink.json").path))
            #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("state.backup.json").path))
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
            browser.moveToSpace(.tab(pinnedOther.id), to: otherSpace)
            pinnedOther.pinnedURL = pinnedOther.url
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
            for _ in 0..<20 where pinnedOther.isAwake {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(fav.isAwake)
            #expect(pinnedActive.isAwake)
            #expect(todayTab.isAwake) // protected by showingDialog
            #expect(!pinnedOther.isAwake) // other-space pin slept cleanly

            // Clearing showingDialog lets todayTab sleep too.
            todayTab.showingDialog = false
            browser.runHousekeeping(now: .now, sleepOverride: 60)
            for _ in 0..<20 where todayTab.isAwake {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(!todayTab.isAwake)
        }

        @Test func formsFastPathSkipsLayoutOnPagesWithoutPasswordInputs() async throws {
            let (webView, waiter) = await makePage("""
                <!doctype html><html><body>
                <input id="txt" type="text" value="hello">
                <button id="btn">Click</button>
                </body></html>
                """, scripts: [Forms.script])
            _ = waiter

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

            // Dirty-flagged interactionState capture clears dirty bit after snapshot.
            let tab = BrowserTab(spaceID: UUID(), url: URL(string: "https://example.test/"))
            tab.interactionState = Data([1, 2, 3])
            tab.interactionStateDirty = false
            let rec = tab.snapshotRecord(forcingInteractionState: false)
            #expect(rec.interactionState == Data([1, 2, 3]))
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

            let host1 = WebHost(frame: NSRect(x: 240, y: 8, width: 752, height: 684))
            let web1 = WKWebView(frame: host1.bounds, configuration: .forTests)
            host1.addSubview(web1)
            root.addSubview(host1)
            root.layoutSubtreeIfNeeded()

            // Single opaque host -> 16pt inset hole is cut.
            glass.cutNowForTests()
            let hole = glass.hole
            #expect(hole != nil)
            if let hole {
                #expect(abs(hole.width - (752 - GlassPanes.inset * 2)) < 1)
                #expect(abs(hole.height - (684 - GlassPanes.inset * 2)) < 1)
            }

            // Two visible hosts (Split View) -> glass goes whole (hole == nil).
            let host2 = WebHost(frame: NSRect(x: 620, y: 8, width: 372, height: 684))
            let web2 = WKWebView(frame: host2.bounds, configuration: .forTests)
            host2.addSubview(web2)
            root.addSubview(host2)
            glass.cutNowForTests()
            #expect(glass.hole == nil)
        }
    }
}
