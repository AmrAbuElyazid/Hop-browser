import AppKit
import Foundation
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
            _ = NSApplication.shared
            return folder
        }()

        /// A fresh browser: one empty "Personal" space, nothing saved.
        static func browser() -> Browser {
            _ = folder
            try? FileManager.default.removeItem(at: Store.stateURL)
            return Browser.load()
        }
    }

    @MainActor @Suite(.serialized) struct ModelTests {
        init() { ImportSource.testBase = ImportTests.fixtures }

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
                browser.splitWithCurrent(b)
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

        @Test func commandsNamedInFullComeFirst() {
            let browser = Scratch.browser()
            _ = browser.newTab(URL(string: "https://example.com/")!)
            let model = CommandBarModel(typed: "copy url")
            let items = CommandSearch.items(for: model, in: browser)
            #expect(items.first?.id == "c-copyURL")
            let partly = CommandSearch.items(for: CommandBarModel(typed: "new"), in: browser)
            #expect(partly.first?.id == "search")
            #expect(partly.contains { $0.id == "c-newSpace" })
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
            ImportSource.testBase = try twoProfileDia(sharedSpace: true)
            defer { ImportSource.testBase = ImportTests.fixtures }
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
            defer { ImportSource.testBase = ImportTests.fixtures }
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
            ImportSource.testBase = try twoProfileDia()
            defer { ImportSource.testBase = ImportTests.fixtures }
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
            let tab = browser.newTab(URL(string: "https://example.com/")!)
            browser.addToFavorites(tab)
            let b = browser.createSpace(name: "B", tint: .green, profileID: a.profileID)
            #expect(browser.currentFavorites.isEmpty)
            browser.select(tab)
            #expect(browser.currentSpaceID == a.id)
            #expect(tab.spaceID == a.id)
            browser.switchToSpace(b)
            #expect(tab.spaceID == a.id)
        }

        /// A space moved to another profile takes its favorites along, asleep,
        /// so nothing loads under the new profile's sign-ins until opened.
        @Test func favoritesMoveWithTheirSpacesProfile() {
            let browser = Scratch.browser()
            let tab = browser.newTab(URL(string: "https://example.com/")!)
            browser.addToFavorites(tab)
            _ = browser.newTab(URL(string: "https://example.org/")!)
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
        /// N22: a space's awake favorite is let go when the space changes profile.
        @Test func favoriteLetGoWhenItsSpaceChangesProfile() {
            let browser = Scratch.browser()
            let tab = browser.newTab(URL(string: "https://example.com/")!)
            browser.addToFavorites(tab)
            browser.select(tab)
            let other = browser.newTab(URL(string: "https://example.org/")!)
            browser.select(other)
            #expect(tab.webView != nil)
            let work = browser.createProfile(named: "Work")
            browser.update(browser.currentSpace, name: browser.currentSpace.name, tint: .blue, profileID: work.id)
            #expect(tab.webView == nil)
        }

        /// N20: tab actions aren't offered from a Little Hop window.
        @Test func littleHopOffersNoMainTabActions() {
            let browser = Scratch.browser()
            _ = browser.newTab(URL(string: "https://example.org/")!)
            browser.activeLittleID = browser.openLittle(URL(string: "https://example.com/")!)
            let items = CommandSearch.items(for: CommandBarModel(typed: "archive tab"), in: browser)
            #expect(!items.contains { $0.id == "c-archiveTab" })
            #expect(!CommandAction.pinTab.available(in: browser))
        }
    }

    /// After moving over: nothing loads that you didn't open.
    @MainActor @Suite(.serialized) struct TabFlowTests {
        init() { ImportSource.testBase = ImportTests.fixtures }

        /// Closing the tab in front goes back to the one you were on before.
        @Test func closingGoesBackToTheLastTab() {
            let browser = Scratch.browser()
            let a = browser.newTab(URL(string: "https://a.example/")!)
            let b = browser.newTab(URL(string: "https://b.example/")!)
            let c = browser.newTab(URL(string: "https://c.example/")!)
            browser.select(a)
            browser.select(c)
            browser.close(c)
            #expect(browser.selectedTab === a)
            browser.close(a)
            #expect(browser.selectedTab === b)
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
