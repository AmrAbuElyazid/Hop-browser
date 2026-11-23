import Foundation
import Testing
@testable import Hop

extension AllTests {
    /// Reading Arc's and Dia's files: made-up copies in Tests/Fixtures/import,
    /// shaped like the real ones.
    @Suite(.serialized) struct ImportTests {
        static let fixtures = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/import")

        init() { ImportSource.testBase = Self.fixtures }

        @Test func arcSidebar() throws {
            let sidebar = try #require(ImportSource.arc.sidebar())
            #expect(sidebar.spaces.map(\.name) == ["Dev", "Personal"])
            #expect(sidebar.spaces[0].sourceID == "s-dev")
            #expect(sidebar.spaces.map(\.profile) == ["Default", "Profile 1"])
            // The javascript: address is dropped; the empty-after-filtering folder stays with its page.
            #expect(sidebar.pinnedCount == 3)
            #expect(sidebar.favoritesByProfile["Default"]?.map(\.title) == ["Mail"])
        }

        @Test func passwordsInAddressesAreDropped() throws {
            let sidebar = try #require(ImportSource.arc.sidebar())
            guard case .item(let item) = sidebar.spaces[1].pinned.first else { Issue.record("no tab"); return }
            #expect(item.url.user() == nil && item.url.password() == nil)
        }

        @Test func diaSidebarFromItsBookmarks() throws {
            let sidebar = try #require(ImportSource.dia.sidebar())
            #expect(sidebar.spaces.map(\.name) == ["MySpace"])
            #expect(sidebar.spaces[0].profile == "Profile 2")
            #expect(sidebar.favoritesByProfile["Profile 2"]?.map(\.title) == ["Mail", "Calendar"])
            // Work › Jira, Work › Docs › Spec, Hacker News, and the loose link.
            #expect(sidebar.pinnedCount == 4)
        }

        @Test func archives() {
            let arc = Import.archive(from: .arc)
            #expect(arc.map(\.title) == ["An old page", "Recipes"])
            #expect(arc[0].space == "s-dev")
            // Seconds since 2001, read as such: newest first, and recent rather than 1970s.
            #expect(arc[0].archivedAt > arc[1].archivedAt)
            #expect(arc[0].archivedAt > Date(timeIntervalSinceReferenceDate: 24 * 365 * 86_400))
            #expect(Import.archive(from: .dia).map(\.title) == ["Archived in Dia"])
        }

        @Test func history() {
            #expect(Import.history(from: .dia, profile: "Profile 2").map(\.title) == ["Notion"])
            #expect(ImportSource.dia.profiles == ["Profile 2"])
        }

        @Test func samePageHoweverWritten() {
            let key = { (text: String) in Import.pageKey(URL(string: text)!) }
            #expect(key("http://gmail.com/") == key("http://gmail.com"))
            #expect(key("https://www.notion.so") == key("https://notion.so/"))
            #expect(key("https://a.example/x?y=1") != key("https://a.example/x"))
            #expect(key("http://localhost:3000/") != key("http://localhost:3001/"))
            #expect(key("https://example.com:443/") == key("https://example.com/"))
            #expect(key("https://example.com:80/") != key("https://example.com/"))
            #expect(key("https://mail.example/#inbox") != key("https://mail.example/#sent"))
        }

        @Test func iconLinksBestFirst() {
            let html = """
                <link rel="stylesheet" href="/a.css"><link rel="icon" sizes="16x16" href="/small.png">
                <LINK REL='icon' sizes='192x192' href='https://cdn.example.com/big.png?v=1&amp;x=2'>
                <link rel="mask-icon" href="/mask.svg"><link href="/touch.png" rel="apple-touch-icon">
                """
            let links = Favicons.iconLinks(in: html, base: URL(string: "https://www.example.com/home")!)
            #expect(links.map(\.absoluteString) == ["https://www.example.com/touch.png", "https://cdn.example.com/big.png?v=1&x=2",
                                                    "https://www.example.com/small.png"])
        }

        /// Opt-in: reads the real Arc and Dia data on this Mac and checks it
        /// parses. Prints counts only. `HOP_REAL_DATA=1 swift test --filter realData`
        @Test(.enabled(if: ProcessInfo.processInfo.environment["HOP_REAL_DATA"] == "1"))
        func realData() {
            ImportSource.testBase = nil
            defer { ImportSource.testBase = Self.fixtures }
            for source in ImportSource.allCases where source.isInstalled {
                let sidebar = source.sidebar()
                let history = source.profiles.map { Import.history(from: source, profile: $0).count }
                print("\(source.rawValue): \(sidebar?.spaces.count ?? 0) spaces, \(sidebar?.pinnedCount ?? 0) pinned, \(sidebar?.favoritesCount ?? 0) favorites, history \(history), archive \(Import.archive(from: source).count), cookies \(ImportCookies.count(in: source))")
                #expect(sidebar != nil)
            }
        }

        /// Opt-in: moving over again onto a copy of the real Hop's state, the
        /// way the user will. Prints counts only; the real Hop isn't touched.
        @Test(.enabled(if: ProcessInfo.processInfo.environment["HOP_REAL_DATA"] == "1"))
        @MainActor func realMoveOverAgain() async throws {
            let real = Store.realFolder.appendingPathComponent("state.json")
            guard FileManager.default.fileExists(atPath: real.path) else { return }
            _ = Scratch.browser()
            try? FileManager.default.removeItem(at: Store.stateURL)
            try FileManager.default.copyItem(at: real, to: Store.stateURL)
            #expect(Store.stateURL.path != real.path)
            let browser = Browser.load()
            ImportSource.testBase = nil
            defer { ImportSource.testBase = Self.fixtures }
            let bundle = await ImportBundle.read(.dia, sidebar: true, history: false, archive: false)
            let result = browser.migrate(bundle)
            let spaces = browser.spaces.map { "\($0.name): \($0.favorites.count) favorites, \($0.pinned.tabIDs.count) pinned, \($0.today.count) today" }
            print("Again: +\(result.spaces) spaces, +\(result.tabs) pinned, +\(result.favorites) favorites; \(spaces)")
            print("Icons: \(bundle.icons.count) from Dia; favorites with an icon: \(browser.spaces.flatMap(\.favorites).filter { browser.tabs[$0]?.favicon != nil }.count)")
        }

        /// Opt-in: moving over from the real Arc into a fresh Hop. Counts only.
        @Test(.enabled(if: ProcessInfo.processInfo.environment["HOP_REAL_DATA"] == "1"))
        @MainActor func realArcIntoFreshHop() async {
            let browser = Scratch.browser()
            ImportSource.testBase = nil
            defer { ImportSource.testBase = Self.fixtures }
            let bundle = await ImportBundle.read(.arc, sidebar: true, history: false, archive: true)
            let result = browser.migrate(bundle)
            print("Arc: +\(result.spaces) spaces, +\(result.tabs) pinned, +\(result.favorites) favorites, +\(result.archived) archived, \(bundle.icons.count) icons; " +
                  "\(browser.spaces.map { "\($0.favorites.count)/\($0.pinned.tabIDs.count)" }), profiles \(browser.profiles.count)")
            #expect(browser.tabs.values.allSatisfy { !$0.isAwake })
        }

        /// Opt-in: asks the real Dia for its pinned tabs (Dia must be running,
        /// and macOS may ask to allow it). Prints counts only.
        @Test(.enabled(if: ProcessInfo.processInfo.environment["HOP_REAL_DATA"] == "1"))
        @MainActor func realDiaPinned() async {
            ImportSource.testBase = nil
            defer { ImportSource.testBase = Self.fixtures }
            let outcome = await DiaScripting.pinnedTabs()
            guard case .found(let found) = outcome else { Issue.record("Dia said \(outcome)"); return }
            print("Dia pinned: \(found.mapValues(\.count))")
            let sidebar = ImportSource.dia.sidebar(pinned: found)
            print("Dia spaces: \(sidebar?.spaces.map { "\($0.name): \(sidebar?.favorites(of: $0).count ?? 0) favorites, \(ArcSidebar.count($0.pinned)) pinned" } ?? [])")
        }
    }
}
