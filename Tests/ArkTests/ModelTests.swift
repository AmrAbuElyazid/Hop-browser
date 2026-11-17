import AppKit
import Foundation
import Testing
@testable import Ark

/// A browser on a throwaway data folder, for model tests. The folder is set
/// once per test run, before anything reads where Ark keeps its data.
@MainActor
enum Scratch {
    static let folder: URL = {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ark-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        setenv("ARK_DATA_DIR", folder.path, 1)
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

    @Test func migratingTwiceAddsNoDuplicateFavoritesOrArchive() {
        let browser = Scratch.browser()
        let bundle = ImportBundle(source: .dia, sidebar: ImportSource.dia.sidebar(), archive: Import.archive(from: .dia))
        _ = browser.migrate(bundle)
        let again = browser.migrate(bundle)
        #expect(again.favorites == 0)
        #expect(again.archived == 0)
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

@MainActor @Suite(.serialized) struct LittleArkTests {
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

    /// N1: favorites brought into a fresh Ark survive the starting space being tidied away, and a relaunch.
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
    func twoProfileDia() throws -> URL {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("ark-dia2-\(UUID().uuidString)")
        let users = base.appendingPathComponent("Dia/User Data")
        for (profile, bar) in [("Default", [["type": "folder", "name": "Home", "children": [["type": "url", "name": "A", "url": "https://a.example/"]]]]),
                               ("Profile 3", [["type": "folder", "name": "Favorites", "children": [["type": "url", "name": "W", "url": "https://w.example/"]]]])] {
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

    /// N15, N5: a profile with only favorites, or only archived tabs, gets a space of its own.
    @Test func profilesWithoutSpacesGetOne() throws {
        ImportSource.testBase = try twoProfileDia()
        defer { ImportSource.testBase = ImportTests.fixtures }
        let browser = Scratch.browser()
        let result = browser.migrate(ImportBundle(source: .dia, sidebar: ImportSource.dia.sidebar(), archive: Import.archive(from: .dia)))
        #expect(result.favorites == 1)
        let work = try #require(browser.profiles.first { $0.name == "Work" })
        let workSpace = try #require(browser.spaces.first { $0.profileID == work.id })
        #expect(browser.favorites[work.id]?.count == 1)
        #expect(browser.archive.first?.spaceID == workSpace.id)
    }

    /// N12: a favorite whose profile has no space isn't shown under another profile.
    @Test func orphanedFavoriteIsNotShownElsewhere() {
        let browser = Scratch.browser()
        let tab = browser.newTab(URL(string: "https://example.com/")!)
        browser.addToFavorites(tab)
        let other = browser.createProfile(named: "Work")
        browser.update(browser.currentSpace, name: browser.currentSpace.name, tint: .blue, profileID: other.id)
        browser.select(tab)
        #expect(browser.selectedTab !== tab)
        #expect(tab.webView == nil)
    }

    /// N14: coming back to a space that shows a favorite shows it from there.
    @Test func favoriteFollowsTheSpaceShowingIt() {
        let browser = Scratch.browser()
        let a = browser.currentSpace
        let tab = browser.newTab(URL(string: "https://example.com/")!)
        browser.addToFavorites(tab)
        browser.select(tab)
        let b = browser.createSpace(name: "B", tint: .green, profileID: a.profileID)
        browser.select(tab)
        #expect(tab.spaceID == b.id)
        browser.switchToSpace(a)
        #expect(tab.spaceID == a.id)
    }

    /// N11: deleting a space lets its Little Ark windows go.
    @Test func deletingASpaceClosesItsLittleArk() {
        let browser = Scratch.browser()
        let work = browser.createSpace(name: "Work", tint: .green, profileID: browser.currentSpace.profileID)
        let id = browser.openLittle(URL(string: "https://example.com/")!)
        #expect(browser.littleTab(id)?.spaceID == work.id)
        browser.delete(work)
        #expect(browser.littleTab(id) == nil)
    }

    /// N18: ⌘W in Little Ark closes it, not a peek in the main window.
    @Test func closeGoesToLittleArkFirst() {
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
    /// N22: a profile's awake favorite, with no space of that profile left, is let go.
    @Test func favoriteLetGoWhenItsProfileLosesItsLastSpace() {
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

    /// N20: tab actions aren't offered from a Little Ark window.
    @Test func littleArkOffersNoMainTabActions() {
        let browser = Scratch.browser()
        _ = browser.newTab(URL(string: "https://example.org/")!)
        browser.activeLittleID = browser.openLittle(URL(string: "https://example.com/")!)
        let items = CommandSearch.items(for: CommandBarModel(typed: "archive tab"), in: browser)
        #expect(!items.contains { $0.id == "c-archiveTab" })
        #expect(!CommandAction.pinTab.available(in: browser))
    }
}
