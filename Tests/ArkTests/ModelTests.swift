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
