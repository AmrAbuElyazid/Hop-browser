import AppKit
import Foundation
import PDFKit
import Testing
@testable import Hop

extension AllTests {
    /// A browser on a throwaway data folder, for model tests. The folder is set
    /// once per test run, before anything reads where Hop keeps its data.
    @MainActor
    enum Scratch {
        static let folder: URL = {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hop-tests-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            setenv("HOP_DATA_DIR", folder.path, 1)
            Passwords.forTests = true
            Library.keepsNoWebsiteData = true
            _ = NSApplication.shared
            return folder
        }()

        /// A fresh browser: one empty "Personal" space, nothing saved.
        static func browser() -> Browser {
            _ = folder
            var seenLibraries: Set<ObjectIdentifier> = []
            for old in Browser.all.allObjects {
                if seenLibraries.insert(ObjectIdentifier(old.library)).inserted {
                    old.library.teardownForTests()
                }
            }
            Store.flushSavesForTests()
            try? FileManager.default.removeItem(at: Store.stateURL)
            try? FileManager.default.removeItem(at: Store.stateBackupURL)
            try? FileManager.default.removeItem(at: Store.statePreShrinkURL)
            return Browser.load()
        }
    }

    @MainActor @Suite(.serialized) struct ModelTests {
        @Test func blockedDomainsAreAddedOnceInTheOrderTheyRead() {
            var settings = AppSettings()
            for typed in ["wall.com", "https://bücher.de/konto", "apple.com", "*.BÜCHER.de", "apple.com:8443"] {
                let added = settings.blockAgentDomain(typed)
                #expect(added, "\(typed)")
            }
            #expect(settings.agentDeniedDomains == ["apple.com", "xn--bcher-kva.de", "wall.com"])
            let refused = !settings.blockAgentDomain("not a domain")
            #expect(refused && settings.agentDeniedDomains.count == 3)
            // Kept by Hop 0.7.12, so it's there already.
            settings.agentDeniedDomains = ["b%c3%bccher.de"]
            let known = settings.blockAgentDomain("bücher.de")
            #expect(known && settings.agentDeniedDomains == ["b%c3%bccher.de"])
            let added = settings.blockAgentDomain("cafe.de") && settings.blockAgentDomain("apple.com")
            #expect(added && settings.agentDeniedDomains == ["apple.com", "b%c3%bccher.de", "cafe.de"])
        }

        init() {
            _ = Scratch.folder
            ImportSource.testBase = ImportTests.fixtures
        }

        @Test func theViewerIsInFrontUnlessReaderSourceOrRawCoversIt() {
            let browser = Scratch.browser()
            let tab = browser.newTab(URL(string: "about:blank")!)
            let other = browser.newTab(URL(string: "about:blank")!)
            tab.pdfViewer = PDFViewerModel(document: PDFDocument(), originalData: Data(), fileName: "a.pdf", sourceURL: nil)
            let text = Data(#"{"a": 1}"#.utf8)
            let json = JSONViewerModel(prepared: JSONViewerModel.prepare(data: text), data: text, fileName: "a.json", sourceURL: nil)
            tab.jsonViewer = json
            #expect(browser.pdfInFront(of: tab) === tab.pdfViewer)
            #expect(browser.jsonTreeInFront(of: tab) === json)
            #expect(browser.pdfInFront(of: other) == nil)
            #expect(browser.jsonTreeInFront(of: other) == nil)

            func reader(_ tab: BrowserTab) -> ReaderPage { ReaderPage(tabID: tab.id, title: "", byline: "", site: "", html: "", baseURL: nil) }
            func source(_ tab: BrowserTab) -> SourcePage { SourcePage(tabID: tab.id, url: nil, text: "", truncated: false, live: false) }
            // Another tab's article or source covers nothing here.
            browser.reader = reader(other)
            browser.source = source(other)
            #expect(browser.pdfInFront(of: tab) != nil && browser.jsonTreeInFront(of: tab) != nil)
            browser.reader = reader(tab)
            #expect(browser.pdfInFront(of: tab) == nil && browser.jsonTreeInFront(of: tab) == nil)
            browser.reader = nil
            browser.source = source(tab)
            #expect(browser.pdfInFront(of: tab) == nil && browser.jsonTreeInFront(of: tab) == nil)
            browser.source = nil
            json.mode = .raw
            #expect(browser.jsonTreeInFront(of: tab) == nil)
        }

        @Test func migratingFromDiaRebuildsItsSidebar() {
            let browser = Scratch.browser()
            let bundle = ImportBundle(source: .dia, sidebar: ImportSource.dia.sidebar(),
                                      history: ["Profile 2": Import.history(from: .dia, profile: "Profile 2")],
                                      archive: Import.archive(from: .dia))
            let result = browser.migrate(bundle)
            #expect(result == ImportResult(spaces: 1, tabs: 4, favorites: 2, history: 1, archived: 1))
            // The empty starting space is tidied away; Dia's main profile is the one in use.
            #expect(browser.spaces.map(\.name) == ["MySpace"])
            #expect(browser.profiles.count == 1)
            #expect(browser.currentFavorites.map(\.displayTitle) == ["Mail", "Calendar"])
            #expect(browser.archive.map(\.title) == ["Archived in Dia"])
            #expect(browser.history(for: browser.currentSpace.profileID).completion(for: "noti")?.text == "notion.so")
        }

        @Test func migratingFromArcMakesItsOtherProfiles() {
            let browser = Scratch.browser()
            let result = browser.migrate(ImportBundle(source: .arc, sidebar: ImportSource.arc.sidebar(), archive: Import.archive(from: .arc)))
            #expect(result.spaces == 2)
            #expect(browser.spaces.map(\.name) == ["Dev", "Personal"])
            #expect(Set(browser.profiles.map(\.name)) == ["Personal", "Home"])
            // Archived tabs go to the space they were archived from.
            let dev = browser.spaces.first { $0.name == "Dev" }!
            #expect(browser.archive.first { $0.title == "An old page" }?.spaceID == dev.id)
        }

        /// Arc's "Personal" came in as "Personal 2" (Hop had a Personal of
        /// another profile); moving over again still finds it.
        @Test func movingOverAgainFindsRenamedSpaces() {
            let browser = Scratch.browser()
            _ = browser.newTab(URL(string: "https://example.com/")!)   // so the starting space stays
            let bundle = ImportBundle(source: .arc, sidebar: ImportSource.arc.sidebar())
            _ = browser.migrate(bundle)
            let names = browser.spaces.map(\.name)
            #expect(names.contains("Personal 2"))
            let again = browser.migrate(bundle)
            #expect(again.spaces == 0 && again.tabs == 0 && again.favorites == 0)
            #expect(browser.spaces.map(\.name) == names)
        }

        /// Moving over again from a space of another profile still brings
        /// Dia's main profile into the profile it went into the first time.
        @Test func movingOverAgainKeepsItsProfile() throws {
            let browser = Scratch.browser()
            let bundle = ImportBundle(source: .dia, sidebar: ImportSource.dia.sidebar(),
                                      history: ["Profile 2": Import.history(from: .dia, profile: "Profile 2")])
            _ = browser.migrate(bundle)
            let first = browser.currentSpace.profileID
            let work = browser.createProfile(named: "Work")
            _ = browser.createSpace(name: "Work", tint: .green, profileID: work.id)
            _ = browser.migrate(bundle)
            #expect(browser.importedProfiles["dia:Profile 2"] == first)
            #expect(browser.history(for: work.id).completion(for: "noti") == nil)
            #expect(browser.history(for: first).completion(for: "noti")?.text == "notion.so")
            browser.saveNow()
            #expect(Browser.load().importedProfiles["dia:Profile 2"] == first)
        }

        /// A move-over from before Hop noted where things went, run again
        /// from another profile's space: the profile chosen in the sheet gets
        /// it, and the space it made before is found there.
        @Test func olderMoveOversGoWhereYouSay() throws {
            let browser = Scratch.browser()
            let bundle = ImportBundle(source: .dia, sidebar: ImportSource.dia.sidebar(),
                                      history: ["Profile 2": Import.history(from: .dia, profile: "Profile 2")])
            _ = browser.migrate(bundle)
            let first = browser.currentSpace.profileID
            // As an older Hop left it.
            browser.importedProfiles = [:]
            browser.spaces.forEach { $0.source = nil }
            let work = browser.createProfile(named: "Work")
            _ = browser.createSpace(name: "Work", tint: .green, profileID: work.id)
            #expect(browser.destination(for: .dia) == work.id)   // nothing known: the profile you're in
            let again = browser.migrate(bundle, into: first)
            #expect(again.spaces == 0)
            #expect(browser.importedProfiles["dia:Profile 2"] == first)
            #expect(browser.destination(for: .dia) == first)
            #expect(browser.history(for: work.id).completion(for: "noti") == nil)
        }

        /// Moving over again into another profile makes its spaces there,
        /// rather than adding to the ones signed in as the first profile.
        @Test func anotherDestinationGetsItsOwnSpaces() throws {
            let browser = Scratch.browser()
            let bundle = ImportBundle(source: .dia, sidebar: ImportSource.dia.sidebar())
            _ = browser.migrate(bundle)
            let first = try #require(browser.spaces.first { $0.name == "MySpace" })
            let work = browser.createProfile(named: "Work")
            let again = browser.migrate(bundle, into: work.id)
            #expect(again.spaces == 1)
            let there = try #require(browser.spaces.first { $0.profileID == work.id && $0.source == first.source })
            #expect(there.favorites.count == 2)
            #expect(first.profileID != work.id)
        }

        /// A first move-over doesn't go into another profile because a space
        /// there happens to share a name and a page.
        @Test func firstMoveOverIgnoresLookalikes() throws {
            let browser = Scratch.browser()
            let mine = browser.currentSpace.profileID
            let work = browser.createProfile(named: "Work")
            let lookalike = browser.createSpace(name: "MySpace", tint: .green, profileID: work.id)
            let tab = browser.newTab(URL(string: "https://news.ycombinator.com/")!, in: lookalike)
            browser.togglePin(tab)
            browser.switchToSpace(browser.spaces[0])
            _ = browser.migrate(ImportBundle(source: .dia, sidebar: ImportSource.dia.sidebar(),
                                             history: ["Profile 2": Import.history(from: .dia, profile: "Profile 2")]))
            #expect(browser.spaces.filter { $0.name.hasPrefix("MySpace") }.count == 2)
            #expect(browser.history(for: work.id).completion(for: "noti") == nil)
            #expect(browser.history(for: mine).completion(for: "noti")?.text == "notion.so")
        }

        /// A pinned tab you closed meanwhile (a popup's opener, say) isn't woken when the tab in front goes.
        @Test func closedOpenerStaysClosed() throws {
            let browser = Scratch.browser()
            _ = browser.migrate(ImportBundle(source: .dia, sidebar: ImportSource.dia.sidebar()))
            let pinned = try #require(browser.currentSpace.pinned.tabIDs.compactMap { browser.tabs[$0] }.first)
            browser.select(pinned)
            let popup = browser.newTab(URL(string: "https://example.com/")!)
            browser.close(pinned)
            browser.select(popup)
            browser.close(popup)
            #expect(!pinned.isAwake)
            #expect(browser.selectedTab == nil)
        }

        /// A favorite moved to the pinned tabs, or a pin unpinned, isn't
        /// brought back as a second copy.
        @Test func movedTabsArentBroughtTwice() throws {
            let browser = Scratch.browser()
            let bundle = ImportBundle(source: .dia, sidebar: ImportSource.dia.sidebar())
            _ = browser.migrate(bundle)
            let favorite = try #require(browser.currentFavorites.first)
            browser.moveFavoriteToPinned(favorite)
            let pinned = try #require(browser.currentSpace.pinned.tabIDs.compactMap { browser.tabs[$0] }.first { $0.title == "Hacker News" })
            browser.move(pinned.id, to: .todayStart)
            let again = browser.migrate(bundle)
            #expect(again.favorites == 0)
            #expect(again.tabs == 0)
        }

        @Test func migratingTwiceAddsNoDuplicateFavoritesOrArchive() {
            let browser = Scratch.browser()
            let bundle = ImportBundle(source: .dia, sidebar: ImportSource.dia.sidebar(), archive: Import.archive(from: .dia))
            _ = browser.migrate(bundle)
            let again = browser.migrate(bundle)
            #expect(again == ImportResult())
            #expect(browser.spaces.map(\.name) == ["MySpace"])
        }

        @Test func pinnedPageTracksTheWholeAddress() {
            let home = URL(string: "https://example.com/docs?q=one#start")!
            let tab = BrowserTab(spaceID: UUID(), url: home, pinnedURL: home)
            #expect(!tab.hasLeftPinnedHome)
            for address in ["https://example.com/other?q=one#start", "https://example.com/docs?q=two#start",
                            "https://example.com/docs?q=one#end", "https://elsewhere.example/docs?q=one#start",
                            "http://example.com/docs?q=one#start", "https://example.com:8443/docs?q=one#start"] {
                tab.url = URL(string: address)
                #expect(tab.hasLeftPinnedHome)
            }
            tab.url = home
            #expect(!tab.hasLeftPinnedHome)
            // WebKit can add the root slash and normalize the host and default port.
            tab.pinnedURL = URL(string: "https://EXAMPLE.com:443")
            tab.url = URL(string: "https://example.com/")
            #expect(!tab.hasLeftPinnedHome)
            tab.url = nil
            #expect(!tab.hasLeftPinnedHome)
        }

        @Test func navigatingAndRestoringAPinKeepsItsOriginalAddress() throws {
            let browser = Scratch.browser()
            let home = URL(string: "https://example.com/docs?q=one#start")!
            let away = URL(string: "https://example.com/docs?q=two")!
            let tab = browser.newTab(home)
            browser.togglePin(tab)
            browser.open(away, mode: .editCurrent)
            #expect(tab.hasLeftPinnedHome)
            #expect(tab.pinnedURL == home)
            browser.saveNow()

            let restored = Browser.load()
            let pin = try #require(restored.tabs[tab.id])
            #expect(pin.url == away)
            #expect(pin.hasLeftPinnedHome)
            restored.returnHome(pin)
            #expect(pin.url == home)
            #expect(pin.pinnedURL == home)
            #expect(!pin.hasLeftPinnedHome)
            restored.load(away, in: pin)
            restored.togglePin(pin)
            #expect(!pin.hasLeftPinnedHome)
            #expect(pin.url == away)
        }

        @Test func favoritesComeAndGo() throws {
            let browser = Scratch.browser()
            let tab = browser.newTab(URL(string: "https://example.com/")!)
            browser.addToFavorites(tab)
            #expect(browser.currentFavorites.map(\.id) == [tab.id])
            #expect(browser.currentSpace.today.isEmpty)
            #expect(tab.pinnedURL == URL(string: "https://example.com/"))
            browser.moveFavoriteToPinned(tab)
            #expect(browser.currentFavorites.isEmpty)
            #expect(browser.currentSpace.pinned.tabIDs == [tab.id])
        }

        @Test func favoritesSurviveASaveAndLoad() throws {
            let browser = Scratch.browser()
            let tab = browser.newTab(URL(string: "https://example.com/")!)
            browser.addToFavorites(tab)
            browser.saveNow()
            let reloaded = Browser.load()
            #expect(reloaded.currentFavorites.map(\.id) == [tab.id])
        }
    }

    @MainActor @Suite(.serialized) struct LittleHopTests {
        @Test func keepingMovesThePageIntoTheMainWindow() {
            let browser = Scratch.browser()
            let id = browser.openLittle(URL(string: "https://example.com/")!)
            let tab = browser.littleTab(id)
            #expect(tab != nil)
            #expect(browser.tabs[id] == nil)
            browser.keepLittle(id)
            #expect(browser.littleTab(id) == nil)
            #expect(browser.currentSpace.today.first == id)
            #expect(browser.selectedTab === tab)
        }

        @Test func closingLetsItGo() {
            let browser = Scratch.browser()
            let id = browser.openLittle(URL(string: "https://example.com/")!)
            browser.closeLittle(id)
            #expect(browser.littleTab(id) == nil)
            #expect(browser.tabs[id] == nil)
            #expect(browser.currentSpace.today.isEmpty)
        }

        @Test func pageCommandsGoToTheSmallWindowInFront() {
            let browser = Scratch.browser()
            let main = browser.newTab(URL(string: "https://example.org/")!)
            let id = browser.openLittle(URL(string: "https://example.com/")!)
            browser.activeLittleID = id
            #expect(browser.pageTab === browser.littleTab(id))
            browser.activeLittleID = nil
            #expect(browser.pageTab === main)
        }

        /// Older state.json files saved this toggle as "littleArk"; keep reading it,
        /// prefer "littleHop" when present, and write only "littleHop".
        @Test func settingsReadLegacyLittleArkKey() throws {
            let legacy = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"littleArk": false}"#.utf8))
            #expect(!legacy.littleHop)
            let modern = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"littleHop": false, "littleArk": true}"#.utf8))
            #expect(!modern.littleHop)
            let encoded = try JSONEncoder().encode(legacy)
            let keys = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            #expect(keys["littleHop"] as? Bool == false)
            #expect(keys["littleArk"] == nil)
        }
    }

    @MainActor @Suite(.serialized) struct SplitTests {
        @Test func theOtherHalfShowsWhenOneGoes() {
            let browser = Scratch.browser()
            let other = browser.newTab(URL(string: "https://other.example/")!)
            func pair() -> (BrowserTab, BrowserTab) {
                let a = browser.newTab(URL(string: "https://a.example/")!)
                let b = browser.newTab(URL(string: "https://b.example/")!)
                browser.select(a)
                browser.openInSplit(b, focusIncoming: false)
                // Away and back: other is now the tab you were on before a.
                browser.select(other)
                browser.select(a)
                #expect(browser.visibleSplit != nil)
                return (a, b)
            }
            // Closed, archived or removed: whichever half was in front, the other shows.
            var (a, b) = pair()
            browser.close(a)
            #expect(browser.selectedTab === b)
            #expect(browser.visibleSplit == nil)
            (a, b) = pair()
            browser.archiveTab(a)
            #expect(browser.selectedTab === b)
            (a, b) = pair()
            browser.togglePin(a)
            browser.remove(a)
            #expect(browser.selectedTab === b)
            // A pinned half stays when closed, and the other half shows.
            (a, b) = pair()
            browser.togglePin(a)
            browser.close(a)
            #expect(browser.selectedTab === b)
            #expect(browser.split(of: a) == nil)
            // The half not in front closing leaves the one in front.
            (a, b) = pair()
            browser.close(b)
            #expect(browser.selectedTab === a)
        }

        @Test func legacyAndModernSplitPersistence() throws {
            let browser = Scratch.browser()
            let a = browser.newTab(URL(string: "https://a.example/")!)
            let b = browser.newTab(URL(string: "https://b.example/")!)
            let c = browser.newTab(URL(string: "https://c.example/")!)
            let d = browser.newTab(URL(string: "https://d.example/")!)
            browser.select(a)
            browser.openInSplit(b, placement: .trailing, focusIncoming: false)
            browser.setSplitWidths([0.35, 0.65])
            browser.select(c)
            browser.openInSplit(d, placement: .trailing, focusIncoming: true)
            browser.saveNow()

            // Reload preserves both splits in the same space and their widths.
            let reloaded = Browser.load()
            #expect(reloaded.currentSpace.splits.count == 2)
            #expect(reloaded.visibleSplit?.tabs.map(\.id) == [c.id, d.id])
            let ab = try #require(reloaded.currentSpace.splits.first { $0.tabIDs == [a.id, b.id] })
            #expect(abs(ab.fraction - 0.35) < 0.001)

            // Simulate a real 0.2.3 state.json with legacy `split` + `fraction` and no `splits` or `id`.
            var top = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: Store.stateURL)) as? [String: Any])
            var spaces = try #require(top["spaces"] as? [[String: Any]])
            spaces[0]["splits"] = nil
            spaces[0]["split"] = ["tabIDs": [a.id.uuidString, b.id.uuidString], "fraction": 0.65]
            spaces[0]["selectedTabID"] = a.id.uuidString
            top["spaces"] = spaces
            try JSONSerialization.data(withJSONObject: top).write(to: Store.stateURL)

            let migrated = Browser.load()
            #expect(migrated.currentSpace.splits.count == 1)
            #expect(migrated.visibleSplit?.tabs.map(\.id) == [a.id, b.id])
            #expect(abs((migrated.visibleSplit?.fraction ?? 0) - 0.65) < 0.001)

            // Re-saving writes `splits` with `widths` and omits legacy `split`.
            migrated.saveNow()
            let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: Store.stateURL)) as? [String: Any])
            let savedSpaces = try #require(saved["spaces"] as? [[String: Any]])
            #expect(savedSpaces[0]["split"] == nil)
            #expect((savedSpaces[0]["splits"] as? [[String: Any]])?.count == 1)
        }

        @Test func threePanesInsertReplaceSeparateAndSwap() throws {
            let browser = Scratch.browser()
            let a = browser.newTab(URL(string: "https://a.example/")!)
            let b = browser.newTab(URL(string: "https://b.example/")!)
            let c = browser.newTab(URL(string: "https://c.example/")!)
            let d = browser.newTab(URL(string: "https://d.example/")!)
            browser.select(a)
            browser.openInSplit(b, placement: .trailing, focusIncoming: true)
            #expect(browser.visibleSplit?.tabs.map(\.id) == [a.id, b.id])
            #expect(browser.selectedTab === b)

            // Adding a 3rd pane expands 2 → 3 panes beside the focused pane.
            browser.openInSplit(c, placement: .trailing, focusIncoming: true)
            #expect(browser.visibleSplit?.tabs.map(\.id) == [a.id, b.id, c.id])
            #expect(browser.visibleSplit?.focusedIndex == 2)

            // Full (3 panes): adding a 4th replaces the least-recently-focused unfocused pane (a), keeping c focused.
            browser.openInSplit(d, placement: .trailing, focusIncoming: true)
            #expect(browser.visibleSplit?.tabs.count == 3)
            #expect(browser.visibleSplit?.tabs.map(\.id).contains(c.id) == true)
            #expect(browser.visibleSplit?.tabs.map(\.id).contains(d.id) == true)
            #expect(browser.visibleSplit?.tabs.map(\.id).contains(a.id) == false)

            // Focus cycling and numbering.
            browser.focusPane(number: 1)
            #expect(browser.visibleSplit?.focusedIndex == 0)
            browser.focusAdjacentPane(-1)
            #expect(browser.visibleSplit?.focusedIndex == 2)

            // Swap and move.
            let beforeSwap = try #require(browser.visibleSplit?.tabs.map(\.id))
            browser.swapPanes()
            let afterSwap = try #require(browser.visibleSplit?.tabs.map(\.id))
            #expect(afterSwap != beforeSwap)

            // Separating one pane shrinks 3 → 2 instead of dissolving.
            browser.separatePane(d)
            #expect(browser.visibleSplit?.tabs.count == 2 || browser.currentSpace.splits.count == 1)
            #expect(browser.tabs[d.id] != nil)
            // Separating the split dissolves it, keeping all tabs.
            browser.select(b)
            browser.separateSplit()
            #expect(browser.currentSpace.splits.isEmpty)
            #expect(browser.selectedTab === b)
        }

        @Test func pinnedSplitCmdWUnloadsAndKeepsSplit() throws {
            let browser = Scratch.browser()
            let other = browser.newTab(URL(string: "https://other.example/")!)
            let a = browser.newTab(URL(string: "https://a.example/")!)
            let b = browser.newTab(URL(string: "https://b.example/")!)
            browser.togglePin(a)
            browser.togglePin(b)
            browser.select(other)
            browser.select(a)
            browser.openInSplit(b, placement: .trailing, focusIncoming: true)
            #expect(browser.visibleSplit != nil)
            #expect(a.isAwake && b.isAwake)

            // ⌘W on an all-pinned split unloads both members, keeps them paired, and goes back to `other`.
            browser.closeSelected()
            #expect(!a.isAwake && !b.isAwake)
            #expect(browser.currentSpace.splits.count == 1)
            #expect(browser.selectedTab === other)

            // Returning to either wakes both back into the split.
            browser.select(a)
            #expect(browser.visibleSplit?.tabs.map(\.id) == [a.id, b.id])
            #expect(a.isAwake && b.isAwake)
        }

        @Test func reopenClosedReturnsTabToItsSplit() {
            let browser = Scratch.browser()
            let a = browser.newTab(URL(string: "https://a.example/")!)
            let b = browser.newTab(URL(string: "https://b.example/")!)
            browser.select(a)
            browser.openInSplit(b, placement: .trailing, focusIncoming: true)
            browser.close(b)
            #expect(browser.visibleSplit == nil)
            #expect(browser.selectedTab === a)

            // ⇧⌘T puts the closed tab right back into a split beside a.
            browser.reopenClosed()
            #expect(browser.visibleSplit?.tabs.count == 2)
            #expect(browser.visibleSplit?.tabs[0] === a)
            #expect(browser.visibleSplit?.tabs[1].url == URL(string: "https://b.example/"))
        }

        @Test func mixedSplitHostSidebarOrderSwitcherAndPinToggle() {
            let browser = Scratch.browser()
            let pinned = browser.newTab(URL(string: "https://pinned.example/")!)
            browser.togglePin(pinned)
            let today1 = browser.newTab(URL(string: "https://t1.example/")!)
            let today2 = browser.newTab(URL(string: "https://t2.example/")!)
            browser.select(pinned)
            browser.openInSplit(today1, placement: .trailing, focusIncoming: true)

            let split = browser.currentSpace.splits[0]
            // Mixed Pinned+Today hosts at the pinned tab's position (borrowing Today).
            #expect(browser.hostTabID(of: split, in: browser.currentSpace) == pinned.id)
            // Sidebar order collapses the split to 1 stop at Pinned's slot (before today2).
            let order = browser.sidebarOrder(in: browser.currentSpace)
            #expect(order.count == 2)
            #expect(order[0] === today1)   // preferred (most recently focused) member of the split
            #expect(order[1] === today2)

            // ⌃Tab collapses the split to one entry, so one ⌃Tab reaches today2 instead of bouncing inside the split.
            browser.select(today2)
            browser.select(today1)
            #expect(browser.switcherEntries.map(\.id) == [today1.id, today2.id])

            // ⌘D on a mixed split pins the unpinned member too; ⌘D again unpins both.
            browser.togglePinSelected()
            #expect(browser.isAllPinned(split, in: browser.currentSpace))
            browser.togglePinSelected()
            #expect(!browser.isAllPinned(split, in: browser.currentSpace))
            #expect(!pinned.isPinned && !today1.isPinned)
        }

        @Test func droppingATabOnThePagesSplitsInsertsAndReplaces() throws {
            let browser = Scratch.browser()
            let a = browser.newTab(URL(string: "https://a.example/")!)
            let b = browser.newTab(URL(string: "https://b.example/")!)
            let c = browser.newTab(URL(string: "https://c.example/")!)
            let d = browser.newTab(URL(string: "https://d.example/")!)
            browser.select(a)

            // Onto the left half of a page alone: a split with the dropped tab leading, and in front.
            browser.dropInSplit(b, at: .insert(index: 0))
            #expect(browser.visibleSplit?.tabs.map(\.id) == [b.id, a.id])
            #expect(browser.selectedTab === b)

            // Into the band between two panes: a third pane there.
            browser.dropInSplit(c, at: .insert(index: 1))
            #expect(browser.visibleSplit?.tabs.map(\.id) == [b.id, c.id, a.id])
            #expect(browser.selectedTab === c)

            // Onto a pane of a full split: in its place; the one replaced goes back to the sidebar.
            browser.dropInSplit(d, at: .replace(a.id))
            #expect(browser.visibleSplit?.tabs.map(\.id) == [b.id, c.id, d.id])
            #expect(browser.split(of: a) == nil)
            #expect(browser.tabs[a.id] != nil)

            // A pane dropped onto another pane of its own split moves there.
            browser.dropInSplit(b, at: .replace(d.id))
            #expect(browser.visibleSplit?.tabs.map(\.id) == [c.id, d.id, b.id])
            #expect(browser.selectedTab === b)
        }

        @Test func movingASplitRowKeepsItsFavoritesWhereTheyAre() throws {
            let browser = Scratch.browser()
            let fav = browser.newTab(URL(string: "https://fav.example/")!)
            browser.addToFavorites(fav)
            let t = browser.newTab(URL(string: "https://t.example/")!)
            let u = browser.newTab(URL(string: "https://u.example/")!)
            browser.select(t)
            browser.openInSplit(fav, placement: .trailing, focusIncoming: false)
            browser.openInSplit(u, placement: .trailing, focusIncoming: false)
            let split = try #require(browser.currentSpace.splits.first)
            #expect(split.tabIDs.count == 3)

            // Pinning the split's row pins its Today tabs; the favorite stays a favorite.
            browser.moveSplit(split.id, to: .pinnedEnd)
            #expect(browser.currentSpace.favorites == [fav.id])
            #expect(browser.currentSpace.pinned.tabIDs == [t.id, u.id])
            #expect(browser.currentSpace.splits.first?.tabIDs.count == 3)
        }

        @Test func splitReviewEdgeCases() throws {
            let browser = Scratch.browser()
            let folder = Folder(name: "Closed", isOpen: false)
            browser.currentSpace.pinned.append(.folder(folder))
            let top = browser.newTab(URL(string: "https://top.example/")!)
            let anchor = browser.newTab(URL(string: "https://anchor.example/")!)
            let p = browser.newTab(URL(string: "https://p.example/")!)
            browser.togglePin(p)
            // Select anchor (not at index 0 of Today) and openNewTabInSplit: row must stay after top, not jump above it.
            browser.move(top.id, to: .todayStart)
            browser.select(anchor)
            let opened = browser.openNewTabInSplit(URL(string: "https://opened.example/")!, beside: anchor)
            #expect(browser.currentSpace.today.first == top.id)
            let split = try #require(browser.split(of: anchor))
            #expect(browser.hostTabID(of: split, in: browser.currentSpace) == anchor.id)

            // 3-pane swapPanes when the last pane is focused swaps with the previous pane (not wrapping to 0).
            let third = browser.newTab(URL(string: "https://third.example/")!)
            browser.openInSplit(third, beside: opened, placement: .trailing, focusIncoming: true)
            #expect(browser.visibleSplit?.tabs.map(\.id) == [anchor.id, opened.id, third.id])
            browser.swapPanes()
            #expect(browser.visibleSplit?.tabs.map(\.id) == [anchor.id, third.id, opened.id])

            // Mixed Pinned+Today split moved into a closed folder keeps Today unpinned, keeps the folder closed,
            // and falls back to hosting at the visible Today tab so nothing disappears from the sidebar.
            browser.separateSplit()
            browser.select(p)
            browser.openInSplit(anchor, placement: .trailing, focusIncoming: true)
            let mixed = try #require(browser.split(of: p))
            browser.moveSplit(mixed.id, to: .into(folder.id))
            #expect(!anchor.isPinned)
            if case .folder(let movedFolder)? = browser.currentSpace.pinned.node(folder.id) {
                #expect(!movedFolder.isOpen)
                #expect(movedFolder.children.tabIDs == [p.id])
            } else {
                Issue.record("expected closed folder")
            }
            #expect(browser.hostTabID(of: mixed, in: browser.currentSpace) == anchor.id)
            #expect(browser.sidebarOrder(in: browser.currentSpace).contains { $0 === anchor || $0 === p })

            // Housekeeping treats splits as one unit: an old unfocused asleep pane doesn't archive while its partner is fresh.
            let old = Date.now.addingTimeInterval(-60 * 60 * 24)
            browser.select(top) // leave the split
            browser.sleep(anchor, keepingState: false)
            #expect(!anchor.isAwake)
            anchor.lastActive = old
            p.lastActive = .now
            #expect(browser.effectiveLastActive(of: anchor, in: browser.currentSpace) == p.lastActive)
            browser.runHousekeeping(now: .now)
            #expect(browser.tabs[anchor.id] != nil)
            #expect(browser.split(of: anchor) != nil)
            // Once its partner is also past the archive window, the unpinned anchor archives cleanly.
            p.lastActive = old
            browser.runHousekeeping(now: .now)
            #expect(browser.tabs[anchor.id] == nil)
            #expect(browser.archive.contains { $0.url == anchor.url })

            // ⌘D on an all-favorites split moves both down into Pinned while keeping them paired.
            browser.separateSplit(mixed.id)
            let f1 = browser.newTab(URL(string: "https://f1.example/")!)
            let f2 = browser.newTab(URL(string: "https://f2.example/")!)
            browser.addToFavorites(f1)
            browser.addToFavorites(f2)
            browser.select(f1)
            browser.openInSplit(f2, placement: .trailing, focusIncoming: true)
            let favSplit = try #require(browser.visibleSplit)
            browser.togglePinSplit(favSplit.id)
            #expect(browser.currentSpace.favorites.isEmpty)
            #expect(browser.currentSpace.pinned.tabIDs.contains(f1.id))
            #expect(browser.currentSpace.pinned.tabIDs.contains(f2.id))
            #expect(browser.split(of: f1)?.id == favSplit.id)
        }

        @Test func splitCommandSearchPrioritizesPreviousNonVisibleTab() {
            let browser = Scratch.browser()
            let a = browser.newTab(URL(string: "https://a.example/")!)
            let b = browser.newTab(URL(string: "https://b.example/")!)
            let c = browser.newTab(URL(string: "https://c.example/")!)
            browser.select(a)
            browser.select(b)
            browser.select(c)

            let items = CommandSearch.items(for: CommandBarModel(typed: ""), in: browser, mode: .split())
            // Most recent non-visible tab (b) comes first, so ⌃⇧= ↩ splits with previous tab.
            if case .tab(let first)? = items.first?.kind {
                #expect(first === b)
            } else {
                Issue.record("expected tab item first in split command bar")
            }
            // Commands are omitted in .split mode.
            let typed = CommandSearch.items(for: CommandBarModel(typed: "library"), in: browser, mode: .split())
            #expect(!typed.contains { if case .command = $0.kind { true } else { false } })
        }

        @Test func validationRepairsCorruptSplitsOnLoad() throws {
            let browser = Scratch.browser()
            let a = browser.newTab(URL(string: "https://a.example/")!)
            let b = browser.newTab(URL(string: "https://b.example/")!)
            let c = browser.newTab(URL(string: "https://c.example/")!)
            browser.saveNow()

            var top = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: Store.stateURL)) as? [String: Any])
            var spaces = try #require(top["spaces"] as? [[String: Any]])
            spaces[0]["splits"] = [
                ["tabIDs": [a.id.uuidString, b.id.uuidString, UUID().uuidString], "widths": [0.0, -1.0, 2.0]],
                ["tabIDs": [b.id.uuidString, c.id.uuidString], "widths": [0.5, 0.5]],  // b already claimed
            ]
            top["spaces"] = spaces
            try JSONSerialization.data(withJSONObject: top).write(to: Store.stateURL)

            let reloaded = Browser.load()
            #expect(reloaded.currentSpace.splits.count == 1)
            #expect(reloaded.currentSpace.splits[0].tabIDs == [a.id, b.id])
            #expect(reloaded.currentSpace.splits[0].widths == [0.5, 0.5])
        }
    }

    @MainActor @Suite(.serialized) struct KeyboardTests {
        @Test func recentTabsComeInTheOrderUsed() {
            let browser = Scratch.browser()
            let a = browser.newTab(URL(string: "https://a.example/")!)
            let b = browser.newTab(URL(string: "https://b.example/")!)
            let c = browser.newTab(URL(string: "https://c.example/")!)
            browser.select(a)
            browser.select(c)
            // ⌃Tab once: back to a. Twice while held: b.
            browser.switcherStep(backwards: false)
            #expect(browser.switcher.map { $0.tabs[$0.index] } == a.id)
            browser.switcherStep(backwards: false)
            #expect(browser.switcher.map { $0.tabs[$0.index] } == b.id)
            browser.switcherCommit()
            #expect(browser.selectedTab === b)
            #expect(browser.switcher == nil)
        }

        @Test func aTabOpenedBehindIsNextInLine() {
            let browser = Scratch.browser()
            browser.newTab(URL(string: "https://a.example/")!)
            let b = browser.newTab(URL(string: "https://b.example/")!)
            // Two links opened behind b: the newer one first, then a.
            browser.openInNewTab(URL(string: "https://c.example/")!, from: b, background: true)
            browser.openInNewTab(URL(string: "https://d.example/")!, from: b, background: true)
            #expect(browser.selectedTab === b)
            let order = browser.recentTabs.map { $0.url?.host() }
            #expect(order == ["b.example", "d.example", "c.example", "a.example"])
            // ⌃Tab once goes to it.
            browser.switcherStep(backwards: false)
            browser.switcherCommit()
            #expect(browser.selectedTab?.url?.host() == "d.example")
            // Closing a tab goes to the one opened behind it too.
            browser.select(b)
            browser.openInNewTab(URL(string: "https://e.example/")!, from: b, background: true)
            browser.close(b)
            #expect(browser.selectedTab?.url?.host() == "e.example")
        }

        /// ⌘T finds favorites and pinned tabs, asleep ones too, by their own
        /// page as well as where they are now, ahead of the engine's suggestions.
        @Test func commandBarFindsFavoritesAndPinnedTabs() {
            let browser = Scratch.browser()
            let favorite = browser.newTab(URL(string: "https://github.com/")!)
            browser.addToFavorites(favorite)
            let pinned = browser.newTab(URL(string: "https://linear.app/")!)
            browser.togglePin(pinned)
            _ = browser.newTab(URL(string: "https://example.com/")!)
            browser.sleep(favorite)
            browser.sleep(pinned)
            // The pinned tab has wandered to another page since.
            pinned.url = URL(string: "https://elsewhere.example/issue/1")!

            let model = CommandBarModel(typed: "git")
            model.suggestions = ["github", "git commands"]
            model.suggestionsFor = "git"
            let items = CommandSearch.items(for: model, in: browser)
            #expect(items.first?.id == "search")
            let tabAt = items.firstIndex { $0.id == "t-" + favorite.id.uuidString }
            let suggestionAt = items.firstIndex { if case .suggestion = $0.kind { true } else { false } }
            #expect(tabAt == 1)
            #expect(suggestionAt.map { $0 > (tabAt ?? .max) } ?? false)
            #expect(items[1].subtitle.hasPrefix("Favorite"))

            let linear = CommandSearch.items(for: CommandBarModel(typed: "linear"), in: browser)
            #expect(linear.contains { $0.id == "t-" + pinned.id.uuidString && $0.subtitle.hasPrefix("Pinned") })
        }

        @Test func arrowsOfferARowsWholeAddressOrSearchToEdit() {
            let browser = Scratch.browser()
            let address = URL(string: "http://example.com:8080/a%20b?q=1#part")!
            func text(_ kind: CommandItem.Kind) -> String? {
                CommandItem(id: "row", kind: kind, title: "Title", subtitle: "", symbol: "globe").editableText
            }
            #expect(text(.history(address)) == address.absoluteString)
            let tab = browser.newTab(address)
            #expect(text(.tab(tab)) == address.absoluteString)
            // A pinned tab not opened yet has only its own page.
            tab.pinnedURL = URL(string: "https://pinned.example/")!
            tab.url = nil
            #expect(text(.tab(tab)) == "https://pinned.example/")
            #expect(text(.suggestion(address)) == "Title")
            #expect(text(.search(address)) == "Title")
            // Already in the field, nothing to edit, or not an address the field opens.
            #expect(text(.go(address)) == nil)
            #expect(text(.command(.copyURL)) == nil)
            #expect(text(.history(URL(string: "data:text/plain,hi")!)) == nil)
        }

        @Test func commandsNamedInFullComeFirst() {
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            _ = browser.newTab(URL(string: "about:blank")!)
            let model = CommandBarModel(typed: "copy url")
            let items = CommandSearch.items(for: model, in: browser)
            #expect(items.first?.id == "c-copyURL")
            let partly = CommandSearch.items(for: CommandBarModel(typed: "new"), in: browser)
            #expect(partly.first?.id == "search")
            for id in ["c-newWindow", "c-newPrivateWindow", "c-newSpace", "c-newFolder"] {
                #expect(partly.contains { $0.id == id })
            }
        }

        @Test func newWindowIsACommandInEveryWindow() {
            let browser = Scratch.browser()
            let privateBrowser = Browser.makePrivate(settings: browser.settings)
            defer {
                privateBrowser.library.teardownForTests()
                browser.library.teardownForTests()
            }
            for browser in [browser, privateBrowser] {
                let items = CommandSearch.items(for: CommandBarModel(typed: "new window"), in: browser)
                #expect(items.first?.title == "New Window")
                #expect(items.first?.subtitle == Shortcuts.shared.glyphs(for: .newWindow))
            }
        }

        /// What the command bar lists from `archive` (address, title; newest first), as places in it.
        private func archivedRows(for typed: String, in archive: [(String, String)]) -> [Int] {
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            browser.archive = archive.enumerated().map { hoursAgo, page in
                ArchivedTab(url: URL(string: page.0)!, title: page.1, archivedAt: .now.addingTimeInterval(-Double(hoursAgo) * 3600),
                            spaceID: browser.currentSpaceID)
            }
            return CommandSearch.items(for: CommandBarModel(typed: typed), in: browser).compactMap { item in
                guard case .archived(let archived) = item.kind else { return nil }
                return browser.archive.firstIndex { $0.id == archived.id }
            }
        }

        @Test func aPageArchivedManyTimesIsListedOnce() {
            // The latest copy stands for the page, even when an older one fits what's typed better.
            let rows = archivedRows(for: "lemon", in: [
                ("https://cake.example/", "Lemon cake"), ("file:///tmp/guide.html", "Lemon guide"),
                ("https://cake.example/", "Lemon"), ("https://cake.example/", "Lemon cake"),
                ("file:///tmp/guide.html", "Lemon guide"), ("https://tart.example/", "Lemon tart"),
            ])
            #expect(rows.sorted() == [0, 1, 5])
        }

        @Test func anArchivedPageIsFoundWhateverElseItsAddressHeld() {
            // Mail and the like keep each message after the #.
            #expect(archivedRows(for: "invoice", in: [
                ("https://mail.example/#inbox", "Inbox"), ("https://mail.example/#inbox/1", "Invoice from the printer"),
            ]) == [1])
            #expect(archivedRows(for: "printer", in: [
                ("https://mail.example/#inbox/2", "Printer is offline"), ("https://mail.example/#inbox/1", "Invoice from the printer"),
            ]).sorted() == [0, 1])
            // The same address, under an older title.
            #expect(archivedRows(for: "invoice", in: [
                ("https://mail.example/", "Inbox"), ("https://mail.example/", "Invoice from the printer"),
            ]) == [1])
        }
    }

    @MainActor @Suite(.serialized) struct HistoryTests {
        @Test func recentRemoveAndClear() {
            let store = HistoryStore(profileID: UUID(), persistent: false)
            store.merge([
                HistoryEntry(url: URL(string: "https://old.example/")!, title: "Old", lastVisit: .now.addingTimeInterval(-7200), visits: 1),
                HistoryEntry(url: URL(string: "https://new.example/")!, title: "New", lastVisit: .now.addingTimeInterval(-60), visits: 1),
            ])
            #expect(store.recent().map(\.title) == ["New", "Old"])
            #expect(store.recent(matching: "old").map(\.title) == ["Old"])
            store.clear(since: .now.addingTimeInterval(-3600))
            #expect(store.recent().map(\.title) == ["Old"])
            store.remove(URL(string: "https://old.example/")!)
            #expect(store.recent().isEmpty)
        }

        /// Moving over again hands in the same counts: they're the other
        /// browser's totals, not visits since the last time.
        @Test func mergingAgainCountsVisitsOnce() {
            func page(_ address: String, _ visits: Int) -> HistoryEntry {
                HistoryEntry(url: URL(string: address)!, title: "Page", lastVisit: .now.addingTimeInterval(-60), visits: visits)
            }
            let store = HistoryStore(profileID: UUID(), persistent: false)
            // Places on one page (its fragments) are remembered as that page, visited that often in all.
            let imported = [page("https://often.example/", 100), page("https://mail.example/#one", 20), page("https://mail.example/#two", 10)]
            func visits(_ address: String) -> Int? { store.recent().first { $0.url.absoluteString == address }?.visits }
            #expect(store.merge(imported) == 2)
            #expect(store.merge(imported) == 0)
            #expect(store.merge(imported) == 0)
            #expect(visits("https://often.example/") == 100)
            #expect(visits("https://mail.example/") == 30)
            // Visited more there since, and more here than there.
            store.merge([page("https://often.example/", 120), page("https://mail.example/", 5)])
            #expect(visits("https://often.example/") == 120)
            #expect(visits("https://mail.example/") == 30)
        }

        /// Two of Dia's profiles brought into one here are one history, read twice.
        @Test func profilesGoingIntoOneAddUp() throws {
            ImportSource.testBase = ImportTests.fixtures
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            func visited(_ address: String, _ visits: Int) -> HistoryEntry {
                HistoryEntry(url: URL(string: address)!, title: "Page", lastVisit: .now.addingTimeInterval(-60), visits: visits)
            }
            let work = browser.createProfile(named: "Profile 9")
            let bundle = ImportBundle(source: .dia, history: ["Profile 2": [visited("https://mail.example/", 20)],
                                                              "Profile 9": [visited("https://mail.example/", 10)]])
            for _ in 1...2 { _ = browser.migrate(bundle, into: work.id) }
            #expect(browser.history(for: work.id).recent().map(\.visits) == [30])
        }

        /// A profile's history may still be loading when you move over again.
        @Test func mergingWhileLoadingCountsVisitsOnce() async throws {
            let id = UUID(), url = URL(string: "https://often.example/")!
            defer { try? FileManager.default.removeItem(at: Store.historyURL(id)) }
            let imported = [HistoryEntry(url: url, title: "Page", lastVisit: .now.addingTimeInterval(-60), visits: 100)]
            Store.saveNow(imported, to: Store.historyURL(id))
            let store = HistoryStore(profileID: id, asyncLoad: true)
            store.record(url, title: "Page")
            #expect(store.merge(imported) == 0)
            await store.waitForLoad()
            #expect(store.recent().map(\.visits) == [101])
        }

        /// "acme" is spread through "Packing checklist for the camping weekend", which was read later.
        @Test func searchingListsRealMatchesBestFirst() {
            let store = HistoryStore(profileID: UUID(), persistent: false)
            func page(_ host: String, _ title: String, days: Double) -> HistoryEntry {
                HistoryEntry(url: URL(string: "https://\(host).example/")!, title: title, lastVisit: .now.addingTimeInterval(-86_400 * days), visits: 1)
            }
            store.merge([
                page("trips", "Packing checklist for the camping weekend", days: 0.1),
                page("notes", "Megacme", days: 1),
                page("shop", "Acme invoices", days: 40),
            ])
            #expect(store.recent(matching: "acme").map(\.title) == ["Acme invoices", "Megacme"])
            // The command bar still offers what only has the letters in order.
            #expect(store.search("acme", limit: 10).count == 3)
        }

        @Test func aHigherLimitListsMoreOfHistoryInTheSameOrder() {
            let store = HistoryStore(profileID: UUID(), persistent: false)
            store.merge((0..<1000).map { n in
                HistoryEntry(url: URL(string: "https://example.com/\(n)")!, title: "Page \(n)", lastVisit: .now.addingTimeInterval(-60 * Double(n)), visits: 1)
            })
            let all = (0..<1000).map { "Page \($0)" }
            #expect(store.recent(limit: 300).map(\.title) == Array(all.prefix(300)))
            #expect(store.recent(limit: 600).map(\.title) == Array(all.prefix(600)))
            #expect(store.recent(limit: 5000).map(\.title) == all)
            let found = store.recent(matching: "page", limit: 5000).map(\.title)
            #expect(found.count == 1000)
            #expect(store.recent(matching: "page", limit: 300).map(\.title) == Array(found.prefix(300)))
        }

        /// The command bar's first letter shouldn't have to build the index.
        @Test func theSearchIndexIsReadyAfterAnImportOrAPartialClear() {
            let store = HistoryStore(profileID: UUID(), persistent: false)
            store.merge([
                HistoryEntry(url: URL(string: "https://old.example/")!, title: "Old", lastVisit: .now.addingTimeInterval(-7200), visits: 1),
                HistoryEntry(url: URL(string: "https://new.example/")!, title: "New", lastVisit: .now, visits: 1),
            ])
            #expect(store.indexed?.count == 2)
            store.clear(since: .now.addingTimeInterval(-3600))
            #expect(store.indexed?.count == 1)
        }

        @Test func searchFollowsATitleChange() {
            let store = HistoryStore(profileID: UUID(), persistent: false)
            let url = URL(string: "https://example.com/")!
            store.record(url, title: "Loading")
            #expect(store.search("loading", limit: 5).count == 1)
            store.updateTitle(url, "Inbox")
            #expect(store.search("loading", limit: 5).isEmpty)
            #expect(store.search("inbox", limit: 5).map(\.title) == ["Inbox"])
        }

        @Test func archiveEntriesCanBeRemoved() {
            let browser = Scratch.browser()
            let tab = browser.newTab(URL(string: "https://example.com/")!)
            browser.archiveTab(tab)
            guard let archived = browser.archive.first else { Issue.record("nothing archived"); return }
            browser.removeFromArchive(archived)
            #expect(browser.archive.isEmpty)
        }
    }

    @MainActor @Suite(.serialized) struct NightReviewTests {
        init() { ImportSource.testBase = ImportTests.fixtures }

        /// N1: favorites brought into a fresh Hop survive the starting space being tidied away, and a relaunch.
        @Test func favoritesSurviveTidyingAndRelaunch() {
            let browser = Scratch.browser()
            _ = browser.migrate(ImportBundle(source: .dia, sidebar: ImportSource.dia.sidebar()))
            #expect(browser.currentFavorites.count == 2)
            let homes = Set(browser.currentFavorites.map(\.spaceID))
            #expect(homes.allSatisfy { id in browser.spaces.contains { $0.id == id } })
            browser.saveNow()
            #expect(Browser.load().currentFavorites.count == 2)
        }

        /// N5: Dia's archive says which profile each tab was in.
        @Test func diaArchiveKnowsItsProfile() {
            #expect(Import.archive(from: .dia).first?.profile == "Profile 2")
        }

        /// N10: ⌘D on a favorite moves it to the pinned tabs rather than doing nothing.
        @Test func pinningAFavoriteMovesItToPinned() {
            let browser = Scratch.browser()
            let tab = browser.newTab(URL(string: "https://example.com/")!)
            browser.addToFavorites(tab)
            browser.togglePin(tab)
            #expect(browser.currentFavorites.isEmpty)
            #expect(browser.currentSpace.pinned.tabIDs == [tab.id])
        }

        /// N8: "library" is the Library command's whole name.
        @Test func libraryIsNamedInFull() {
            let browser = Scratch.browser()
            let items = CommandSearch.items(for: CommandBarModel(typed: "library"), in: browser)
            #expect(items.first?.id == "c-library")
        }

        /// N9: composed and decomposed accents match each other.
        @Test func accentsMatchEitherWay() {
            #expect(Fuzzy.score("cafe\u{301}", "Le Café") >= 10)
            #expect(Fuzzy.score("café", "le cafe\u{301}") >= 10)
        }
    }

    @MainActor @Suite(.serialized) struct NightReviewRound2Tests {
        /// A Dia with a second profile holding only favorites and archived tabs.
        func twoProfileDia(sharedSpace: Bool = false) throws -> URL {
            let base = FileManager.default.temporaryDirectory.appendingPathComponent("hop-dia2-\(UUID().uuidString)")
            let users = base.appendingPathComponent("Dia/User Data")
            var second: [[String: Any]] = [["type": "folder", "name": "Favorites", "children": [["type": "url", "name": "W", "url": "https://w.example/"]]]]
            if sharedSpace { second.append(["type": "folder", "name": "Home", "children": [["type": "url", "name": "B", "url": "https://b.example/"]]]) }
            for (profile, bar) in [("Default", [["type": "folder", "name": "Home", "children": [["type": "url", "name": "A", "url": "https://a.example/"]]]] as [[String: Any]]),
                                   ("Profile 3", second)] {
                let folder = users.appendingPathComponent(profile)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: folder.appendingPathComponent("History").path, contents: Data())
                let bookmarks: [String: Any] = ["roots": ["bookmark_bar": ["type": "folder", "children": bar]]]
                try JSONSerialization.data(withJSONObject: bookmarks).write(to: folder.appendingPathComponent("Bookmarks"))
            }
            let state: [String: Any] = ["profile": ["info_cache": ["Default": ["name": "Me"], "Profile 3": ["name": "Work"]]]]
            try JSONSerialization.data(withJSONObject: state).write(to: users.appendingPathComponent("Local State"))
            let archive: [String: Any] = ["version": 1, "containers": [["archivedTabs": [["url": "https://old-work.example/", "title": "Old work",
                                           "archiveDate": 800_000_000.0, "spaceID": "x", "id": "y"]],
                                          "id": ["profile": ["_0": "Profile 3"]]]]]
            try JSONSerialization.data(withJSONObject: archive).write(to: base.appendingPathComponent("Dia/StorableAutoArchive.json"))
            return base
        }

        /// Dia names a pinned tab's space, not its profile: with two profiles,
        /// a space name both have, or a space with only pinned tabs, isn't guessed at.
        @Test func diaPinnedTabsArentGuessedAcrossProfiles() throws {
            let base = try twoProfileDia(sharedSpace: true)
            ImportSource.testBase = base
            defer {
                ImportSource.testBase = ImportTests.fixtures
                try? FileManager.default.removeItem(at: base)
            }
            let pinned = ["Home": [ArcSidebar.Item(title: "P", url: URL(string: "https://p.example/")!)],
                          "Loose": [ArcSidebar.Item(title: "L", url: URL(string: "https://l.example/")!)]]
            let sidebar = try #require(ImportSource.dia.sidebar(pinned: pinned))
            #expect(sidebar.spaces.filter { $0.name == "Home" }.count == 2)
            #expect(sidebar.spaces.allSatisfy { $0.favorites.isEmpty })
            #expect(!sidebar.spaces.contains { $0.name == "Loose" })
        }

        /// An empty space folder still says whose a space is.
        @Test func emptyFoldersSayWhoseASpaceIs() throws {
            let base = try twoProfileDia()
            ImportSource.testBase = base
            defer {
                ImportSource.testBase = ImportTests.fixtures
                try? FileManager.default.removeItem(at: base)
            }
            // Profile 3 gets an empty "Home" too, and an empty "Reading" of its own.
            let file = base.appendingPathComponent("Dia/User Data/Profile 3/Bookmarks")
            var top = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            var roots = try #require(top["roots"] as? [String: Any])
            var bar = try #require(roots["bookmark_bar"] as? [String: Any])
            var children = try #require(bar["children"] as? [[String: Any]])
            children += [["type": "folder", "name": "Home", "children": []], ["type": "folder", "name": "Reading", "children": []]]
            bar["children"] = children; roots["bookmark_bar"] = bar; top["roots"] = roots
            try JSONSerialization.data(withJSONObject: top).write(to: file)
            let pinned = ["Home": [ArcSidebar.Item(title: "P", url: URL(string: "https://p.example/")!)],
                          "Reading": [ArcSidebar.Item(title: "R", url: URL(string: "https://r.example/")!)]]
            let sidebar = try #require(ImportSource.dia.sidebar(pinned: pinned))
            #expect(sidebar.spaces.first { $0.name == "Home" }?.favorites.isEmpty == true)
            #expect(sidebar.spaces.first { $0.name == "Reading" }?.profile == "Profile 3")
        }

        /// N15, N5: a profile with only favorites, or only archived tabs, gets a space of its own.
        @Test func profilesWithoutSpacesGetOne() throws {
            let base = try twoProfileDia()
            ImportSource.testBase = base
            defer {
                ImportSource.testBase = ImportTests.fixtures
                try? FileManager.default.removeItem(at: base)
            }
            let browser = Scratch.browser()
            let result = browser.migrate(ImportBundle(source: .dia, sidebar: ImportSource.dia.sidebar(), archive: Import.archive(from: .dia)))
            #expect(result.favorites == 1)
            let work = try #require(browser.profiles.first { $0.name == "Work" })
            let workSpace = try #require(browser.spaces.first { $0.profileID == work.id })
            #expect(workSpace.favorites.count == 1)
            #expect(browser.archive.first?.spaceID == workSpace.id)
        }

        /// Favorites belong to their space: another space of the same profile
        /// doesn't show them, and opening one goes to its own space.
        @Test func favoritesAreTheirSpacesOwn() {
            let browser = Scratch.browser()
            let a = browser.currentSpace
            let tab = browser.newTab(URL(string: "https://fav.invalid/")!)
            browser.addToFavorites(tab)
            let b = browser.createSpace(name: "B", tint: .green, profileID: a.profileID)
            #expect(browser.currentFavorites.isEmpty)
            browser.select(tab)
            #expect(browser.currentSpaceID == a.id)
            #expect(tab.spaceID == a.id)
            browser.switchToSpace(b)
            #expect(tab.spaceID == a.id)
        }

        /// A space moved to another profile takes its awake favorites along, asleep,
        /// so nothing loads under the new profile's sign-ins until opened.
        @Test func favoritesMoveWithTheirSpacesProfile() {
            let browser = Scratch.browser()
            let tab = browser.newTab(URL(string: "https://fav.invalid/")!)
            browser.addToFavorites(tab)
            _ = browser.newTab(URL(string: "https://other.invalid/")!)
            #expect(tab.webView != nil)
            let work = browser.createProfile(named: "Work")
            browser.update(browser.currentSpace, name: browser.currentSpace.name, tint: .blue, profileID: work.id)
            #expect(tab.webView == nil)
            #expect(browser.currentFavorites.map(\.id) == [tab.id])
        }

        /// Favorites saved the old way, per profile, stay together in the
        /// space you were in.
        @Test func oldProfileFavoritesComeToTheirSpace() throws {
            let browser = Scratch.browser()
            let a = browser.currentSpace
            let b = browser.createSpace(name: "B", tint: .green, profileID: a.profileID)
            let tab = browser.newTab(URL(string: "https://example.com/")!, in: b)
            browser.addToFavorites(tab)
            let other = browser.newTab(URL(string: "https://example.org/")!, in: a)
            browser.addToFavorites(other)
            browser.switchToSpace(b)
            browser.saveNow()
            // Rewrite the file as an older Hop wrote it.
            var top = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: Store.stateURL)) as? [String: Any])
            var spaces = try #require(top["spaces"] as? [[String: Any]])
            for index in spaces.indices { spaces[index]["favorites"] = nil; spaces[index]["recent"] = nil }
            top["spaces"] = spaces
            top["favorites"] = [a.profileID.uuidString: [other.id.uuidString, tab.id.uuidString]]
            try JSONSerialization.data(withJSONObject: top).write(to: Store.stateURL)
            let reloaded = Browser.load()
            #expect(reloaded.space(b.id)?.favorites == [other.id, tab.id])
            #expect(reloaded.space(a.id)?.favorites.isEmpty == true)
        }

        /// Old favorites of a profile that no longer had a space get one.
        @Test func oldFavoritesWithoutASpaceGetOne() throws {
            let browser = Scratch.browser()
            let tab = browser.newTab(URL(string: "https://example.com/")!)
            browser.addToFavorites(tab)
            browser.saveNow()
            var top = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: Store.stateURL)) as? [String: Any])
            var spaces = try #require(top["spaces"] as? [[String: Any]])
            for index in spaces.indices { spaces[index]["favorites"] = nil; spaces[index]["recent"] = nil }
            top["spaces"] = spaces
            // A second profile whose last space is gone, still holding a favorite.
            let gone = UUID()
            var profiles = try #require(top["profiles"] as? [[String: Any]])
            profiles.append(["id": gone.uuidString, "name": "Work"])
            top["profiles"] = profiles
            var tabs = try #require(top["tabs"] as? [[String: Any]])
            let orphan = UUID()
            tabs.append(["id": orphan.uuidString, "spaceID": UUID().uuidString, "url": "https://work.example/", "title": "Work",
                         "pinnedURL": "https://work.example/", "lastActive": 0])
            top["tabs"] = tabs
            top["favorites"] = [browser.currentSpace.profileID.uuidString: [tab.id.uuidString], gone.uuidString: [orphan.uuidString]]
            try JSONSerialization.data(withJSONObject: top).write(to: Store.stateURL)
            let reloaded = Browser.load()
            let work = try #require(reloaded.spaces.first { $0.profileID == gone })
            #expect(work.name == "Work")
            #expect(work.favorites == [orphan])
            #expect(reloaded.currentSpace.favorites == [tab.id])
        }

        /// A space given no name takes its profile's, numbered only when that's taken.
        @Test func unnamedSpacesAreNamedAfterTheirProfile() {
            let browser = Scratch.browser()
            let personal = browser.currentSpace.profileID
            let work = browser.createProfile(named: "Work").id
            for profile in [work, work, personal] {
                let offered = browser.unnamedSpaceName(profileID: profile)
                #expect(browser.createSpace(name: "", tint: .green, profileID: profile).name == offered)
            }
            #expect(browser.spaces.map(\.name) == ["Personal", "Work", "Work 2", "Personal 2"])
        }

        /// Deleting a space doesn't make the next unnamed one share another's name.
        @Test func unnamedSpacesNeverRepeatAName() {
            let browser = Scratch.browser()
            let profile = browser.currentSpace.profileID
            let second = browser.createSpace(name: "", tint: .green, profileID: profile)
            _ = browser.createSpace(name: "", tint: .teal, profileID: profile)
            browser.delete(second)
            _ = browser.createSpace(name: "", tint: .green, profileID: profile)
            #expect(browser.spaces.map(\.name) == ["Personal", "Personal 3", "Personal 2"])
        }

        /// Only spaces typed is no name; around one, they're dropped. A name you give may repeat.
        @Test func newSpaceNamesAreTrimmed() {
            let browser = Scratch.browser()
            let profile = browser.currentSpace.profileID
            #expect(browser.createSpace(name: "  \n", tint: .green, profileID: profile).name == "Personal 2")
            #expect(browser.createSpace(name: " Side ", tint: .teal, profileID: profile).name == "Side")
            #expect(browser.createSpace(name: "Side", tint: .teal, profileID: profile).name == "Side")
        }

        /// N11: deleting a space lets its Little Hop windows go.
        @Test func deletingASpaceClosesItsLittleHop() {
            let browser = Scratch.browser()
            let work = browser.createSpace(name: "Work", tint: .green, profileID: browser.currentSpace.profileID)
            let id = browser.openLittle(URL(string: "https://example.com/")!)
            #expect(browser.littleTab(id)?.spaceID == work.id)
            browser.delete(work)
            #expect(browser.littleTab(id) == nil)
        }

        /// N18: ⌘W in Little Hop closes it, not a peek in the main window.
        @Test func closeGoesToLittleHopFirst() {
            let browser = Scratch.browser()
            let opener = browser.newTab(URL(string: "https://example.org/")!)
            browser.peek(URL(string: "https://example.net/")!, from: opener)
            let id = browser.openLittle(URL(string: "https://example.com/")!)
            browser.activeLittleID = id
            browser.closeSelected()
            #expect(browser.littleTab(id) == nil)
            #expect(browser.peek != nil)
        }
    }

    @MainActor @Suite(.serialized) struct NightReviewRound3Tests {
        /// N20: tab actions aren't offered from a Little Hop window.
        @Test func littleHopOffersNoMainTabActions() {
            let browser = Scratch.browser()
            _ = browser.newTab(URL(string: "https://main.invalid/")!)
            browser.activeLittleID = browser.openLittle(URL(string: "https://little.invalid/")!)
            let items = CommandSearch.items(for: CommandBarModel(typed: "archive tab"), in: browser)
            #expect(!items.contains { $0.id == "c-archiveTab" })
            #expect(!CommandAction.pinTab.available(in: browser))
        }
    }

    /// After moving over: nothing loads that you didn't open.
    @MainActor @Suite(.serialized) struct TabFlowTests {
        init() { ImportSource.testBase = ImportTests.fixtures }

        /// Closing the tab in front shows the next one down, whichever tab you
        /// were on before; closing the last shows the one above.
        @Test func closingShowsTheTabBelowThenAbove() {
            let browser = Scratch.browser()
            let last = browser.newTab(URL(string: "https://last.example/")!)
            let below = browser.newTab(URL(string: "https://below.example/")!)
            let closing = browser.newTab(URL(string: "https://closing.example/")!)
            let before = browser.newTab(URL(string: "https://before.example/")!)
            browser.select(before)
            browser.select(closing)
            browser.close(closing)
            #expect(browser.selectedTab === below)
            browser.select(before)
            browser.select(last)
            browser.close(last)
            #expect(browser.selectedTab === below)
        }

        /// A tab opened from another (⌘T, or a link in front or behind) goes
        /// back to it, even after you've been elsewhere.
        @Test func closingGoesBackToWhereItWasOpenedFrom() throws {
            let browser = Scratch.browser()
            _ = browser.newTab(URL(string: "https://below.example/")!)
            let page = browser.newTab(URL(string: "https://page.example/")!)
            let other = browser.newTab(URL(string: "https://other.example/")!)
            let link = URL(string: "https://link.example/")!
            let ways: [(String, () -> Void)] = [
                ("⌘T", { browser.open(link, mode: .newTab) }),
                ("archived tab in ⌘T", {
                    browser.restore(ArchivedTab(url: link, title: "Link", archivedAt: .now, spaceID: browser.currentSpaceID))
                }),
                ("link in front", { browser.openInNewTab(link, from: page, background: false) }),
                ("link behind", { browser.openInNewTab(link, from: page, background: true) }),
                ("duplicate", { browser.duplicate(page) }),
            ]
            for (way, open) in ways {
                browser.select(page)
                let had = Set(browser.tabs.keys)
                open()
                let id = try #require(browser.tabs.keys.first { !had.contains($0) })
                let opened = try #require(browser.tabs[id])
                browser.select(opened)
                browser.select(other)
                browser.select(opened)
                browser.close(opened)
                #expect(browser.selectedTab === page, "\(way)")
            }
        }

        /// Closing a page shows the link just opened behind it, unless the
        /// page has somewhere of its own to go back to.
        @Test func closingShowsALinkOpenedBehindAfterItsOrigin() throws {
            let browser = Scratch.browser()
            _ = browser.newTab(URL(string: "https://below.example/")!)
            let page = browser.newTab(URL(string: "https://page.example/")!)
            _ = browser.newTab(URL(string: "https://above.example/")!)
            let link = URL(string: "https://link.example/")!
            browser.select(page)
            browser.openInNewTab(link, from: page, background: false)
            let opened = try #require(browser.selectedTab)
            browser.openInNewTab(link, from: opened, background: true)
            browser.close(opened)
            #expect(browser.selectedTab === page)
            browser.openInNewTab(link, from: page, background: true)
            let behind = try #require(browser.currentSpace.today.first.flatMap { browser.tabs[$0] })
            browser.close(page)
            #expect(browser.selectedTab === behind)
        }

        /// A link opened from a peek goes back to the page under it: the peek is gone.
        @Test func closingATabOpenedFromAPeekGoesBackUnderIt() throws {
            let browser = Scratch.browser()
            let page = browser.newTab(URL(string: "https://page.example/")!)
            _ = browser.newTab(URL(string: "https://other.example/")!)
            let link = URL(string: "https://link.example/")!
            browser.select(page)
            browser.peek(link, from: page)
            browser.openInNewTab(link, from: try #require(browser.peek), background: false)
            browser.close(try #require(browser.selectedTab))
            #expect(browser.selectedTab === page)
            // One kept as a tab, too.
            browser.peek(link, from: page)
            browser.keepPeek()
            browser.close(try #require(browser.selectedTab))
            #expect(browser.selectedTab === page)
        }

        /// Where it was opened from is gone: the next one down, as for any tab.
        @Test func closingAfterItsOriginClosedShowsTheTabBelow() throws {
            let browser = Scratch.browser()
            let below = browser.newTab(URL(string: "https://below.example/")!)
            let origin = browser.newTab(URL(string: "https://origin.example/")!)
            let next = browser.newTab(URL(string: "https://before.example/")!)
            browser.select(origin)
            browser.open(URL(string: "https://opened.example/")!, mode: .newTab)
            let opened = try #require(browser.selectedTab)
            browser.close(origin)
            // Not simply the last one visited.
            browser.select(below)
            browser.select(opened)
            browser.close(opened)
            #expect(browser.selectedTab === next)
        }

        /// The next one down is one you've opened: a sleeping bookmark between
        /// is passed over, not loaded.
        @Test func closingPassesOverAnUntouchedBookmark() throws {
            let browser = Scratch.browser()
            _ = browser.migrate(ImportBundle(source: .dia, sidebar: ImportSource.dia.sidebar()))
            let bookmark = try #require(browser.currentSpace.pinned.visibleTabIDs.first.flatMap { browser.tabs[$0] })
            let below = browser.newTab(URL(string: "https://below.example/")!)
            let above = browser.newTab(URL(string: "https://above.example/")!)
            browser.addToFavorites(above)
            browser.select(below)
            browser.select(above)
            browser.close(above)
            #expect(browser.selectedTab === below)
            #expect(!bookmark.isAwake)
        }

        /// A pinned tab in a closed folder has no row of its own: the next one
        /// down is the first below the folder, else the one above it.
        @Test func closingInAClosedFolderShowsTheTabBelowTheFolder() throws {
            let browser = Scratch.browser()
            let space = browser.currentSpace
            let today = browser.newTab(URL(string: "https://today.example/")!)
            let above = browser.newTab(URL(string: "https://above.example/")!)
            let inside = browser.newTab(URL(string: "https://inside.example/")!)
            let below = browser.newTab(URL(string: "https://below.example/")!)
            let folder = Folder(id: UUID(), name: "Folder", isOpen: true, children: [])
            space.today = [today.id]
            space.pinned = [.tab(above.id), .folder(folder), .tab(below.id)]
            space.pinned.insert(.tab(inside.id), parent: folder.id, at: 0)
            for tab in [above, inside, below] { tab.pinnedURL = tab.url }
            space.pinned.updateFolder(folder.id) { $0.isOpen = false }
            for tab in [above, below, today, inside] { browser.select(tab) }
            #expect(!browser.sidebarOrder(in: space).contains { $0 === inside })
            browser.close(inside)
            #expect(browser.selectedTab === below)
            // With nothing open below it.
            space.today = []
            space.pinned.remove(id: below.id)
            for tab in [above, inside] { browser.select(tab) }
            browser.close(inside)
            #expect(browser.selectedTab === above)
        }

        /// A pinned tab stays when it's closed. Opened again from the sidebar,
        /// it has nowhere to go back to.
        @Test func aPinnedTabClosedForgetsWhereItWasOpenedFrom() throws {
            let browser = Scratch.browser()
            let origin = browser.newTab(URL(string: "https://origin.example/")!)
            let below = browser.newTab(URL(string: "https://below.example/")!)
            browser.select(origin)
            browser.open(URL(string: "https://pin.example/")!, mode: .newTab)
            let pin = try #require(browser.selectedTab)
            browser.move(below.id, to: .pinnedEnd)
            browser.move(pin.id, to: .before(below.id))
            browser.close(pin)
            #expect(browser.selectedTab === origin)
            browser.select(below)
            browser.select(pin)
            browser.close(pin)
            #expect(browser.selectedTab === below)
        }

        /// Moved to another space, a tab leaves where it was opened from behind.
        @Test func aMovedTabForgetsWhereItWasOpenedFrom() throws {
            let browser = Scratch.browser()
            let home = browser.currentSpace
            let origin = browser.newTab(URL(string: "https://origin.example/")!)
            let below = browser.newTab(URL(string: "https://below.example/")!)
            browser.select(origin)
            browser.open(URL(string: "https://moved.example/")!, mode: .newTab)
            let moved = try #require(browser.selectedTab)
            let away = browser.createSpace(name: "Away", tint: .green, profileID: home.profileID)
            browser.moveToSpace(.tab(moved.id), to: away)
            browser.moveToSpace(.tab(moved.id), to: home)
            browser.switchToSpace(home)
            home.today = [origin.id, moved.id, below.id]
            browser.select(below)
            browser.select(moved)
            browser.close(moved)
            #expect(browser.selectedTab === below)
        }

        /// ⌘W on two pinned panes shows a link just opened behind either.
        @Test func unloadingAPinnedSplitShowsALinkOpenedBehindEitherPane() throws {
            let browser = Scratch.browser()
            let below = browser.newTab(URL(string: "https://below.example/")!)
            let left = browser.newTab(URL(string: "https://left.example/")!)
            let right = browser.newTab(URL(string: "https://right.example/")!)
            for tab in [left, right, below] { browser.move(tab.id, to: .pinnedEnd) }
            browser.select(below)
            browser.select(left)
            browser.openInSplit(right, beside: left, focusIncoming: false)
            browser.openInNewTab(URL(string: "https://link.example/")!, from: right, background: true)
            let link = try #require(browser.currentSpace.today.first.flatMap { browser.tabs[$0] })
            let split = try #require(browser.split(containing: left.id, in: browser.currentSpace))
            browser.unloadPinnedSplit(split, in: browser.currentSpace)
            #expect(browser.selectedTab === link)
        }

        /// Closing the last tab you opened leaves the space empty: imported
        /// bookmarks and favorites stay asleep.
        @Test func closingNeverWakesAnUntouchedBookmark() {
            let browser = Scratch.browser()
            _ = browser.migrate(ImportBundle(source: .dia, sidebar: ImportSource.dia.sidebar()))
            let tab = browser.newTab(URL(string: "https://example.com/")!)
            browser.close(tab)
            #expect(browser.selectedTab == nil)
            #expect(browser.tabs.values.allSatisfy { !$0.isAwake })
            // ⌃Tab has nothing to go back to either.
            browser.switcherStep(backwards: false)
            #expect(browser.switcher == nil)
        }

        /// A pinned tab you've closed isn't gone back to.
        @Test func closedPinnedTabIsNotGoneBackTo() throws {
            let browser = Scratch.browser()
            _ = browser.migrate(ImportBundle(source: .dia, sidebar: ImportSource.dia.sidebar()))
            let pinnedID = try #require(browser.currentSpace.pinned.tabIDs.first)
            let pinned = try #require(browser.tabs[pinnedID])
            let other = browser.newTab(URL(string: "https://example.com/")!)
            browser.select(pinned)
            browser.close(pinned)
            #expect(browser.selectedTab === other)
            browser.close(other)
            #expect(browser.selectedTab == nil)
            #expect(!pinned.isAwake)
        }

        /// Dia's folders come in nested as they were (Dia shows them one level
        /// deep, as "Work › Docs"), closed until opened.
        @Test func diaFoldersStayNested() throws {
            let browser = Scratch.browser()
            _ = browser.migrate(ImportBundle(source: .dia, sidebar: ImportSource.dia.sidebar()))
            guard case .folder(let work)? = browser.currentSpace.pinned.first else { Issue.record("no folder"); return }
            #expect(work.name == "Work")
            #expect(!work.isOpen)
            guard case .folder(let docs)? = work.children.last else { Issue.record("no nested folder"); return }
            #expect(docs.name == "Docs")
            #expect(docs.children.count == 1)
        }
    }

    /// Dia's pinned tabs, which Dia hands out over AppleScript.
    @MainActor @Suite(.serialized) struct DiaPinnedTests {
        init() { ImportSource.testBase = ImportTests.fixtures }

        @Test func parsesWhatDiaSays() {
            func list(_ items: [NSAppleEventDescriptor]) -> NSAppleEventDescriptor {
                let list = NSAppleEventDescriptor.list()
                for (index, item) in items.enumerated() { list.insert(item, at: index + 1) }
                return list
            }
            let text = { (value: String) in NSAppleEventDescriptor(string: value) }
            let space = list([text("MySpace"),
                              list([text("https://notion.so"), text("javascript:alert(1)"), text("https://example.com/a"), text("https://notion.so")]),
                              list([text("Notion"), text("Bad"), text(""), text("Again")]),
                              list([.init(boolean: true), .init(boolean: true), .init(boolean: false), .init(boolean: true)])])
            let found = DiaScripting.parse(list([space]))
            // Pinned only, web pages only, each once.
            #expect(found["MySpace"]?.map(\.title) == ["Notion"])
        }

        /// Dia's pinned tabs become each space's favorites, in Dia's order,
        /// and a space with only pinned tabs comes over too.
        @Test func pinnedTabsBecomeFavorites() async {
            let browser = Scratch.browser()
            let bundle = await ImportBundle.read(.dia, sidebar: true, history: false, archive: false)
            #expect(bundle.diaPinned != nil)
            let result = browser.migrate(bundle)
            #expect(result.pinnedMissed == nil)
            let mySpace = browser.spaces.first { $0.name == "MySpace" }
            #expect(mySpace?.favorites.compactMap { browser.tabs[$0]?.displayTitle } == ["Translate", "Mail", "Chat"])
            let reading = browser.spaces.first { $0.name == "Reading" }
            #expect(reading?.favorites.compactMap { browser.tabs[$0]?.displayTitle } == ["Papers"])
        }

        /// Moved over once without the pinned tabs (as before Hop asked Dia),
        /// then again with them: the icons come in Dia's order, none twice.
        @Test func secondMoveOverAddsThemInOrder() async {
            let browser = Scratch.browser()
            _ = browser.migrate(ImportBundle(source: .dia, sidebar: ImportSource.dia.sidebar()))
            let result = browser.migrate(await ImportBundle.read(.dia, sidebar: true, history: false, archive: false))
            #expect(result.spaces == 1)   // Reading, which has only pinned tabs
            #expect(result.tabs == 0)
            let mySpace = browser.spaces.first { $0.name == "MySpace" }
            // Mail and Calendar came the first time; Calendar isn't one of Dia's pinned tabs, so it stays where it was.
            #expect(mySpace?.favorites.compactMap { browser.tabs[$0]?.displayTitle } == ["Mail", "Calendar", "Translate", "Chat"])
        }
    }
}
