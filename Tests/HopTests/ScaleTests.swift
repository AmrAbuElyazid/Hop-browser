import AppKit
import Foundation
import Testing
@testable import Hop

extension AllTests {
    /// Real-size timings, on a copy of the real Dia and Arc data on this Mac.
    /// Opt in: `HOP_REAL_DATA=1 swift test --filter ScaleTests`. Prints timings only.
    @MainActor @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["HOP_REAL_DATA"] == "1"))
    struct ScaleTests {
        func time(_ label: String, repeat count: Int = 1, _ work: () -> Void) -> Duration {
            let clock = ContinuousClock()
            let elapsed = clock.measure { for _ in 0..<count { work() } } / count
            print("⏱ \(label): \(elapsed.formatted(.units(allowed: [.milliseconds, .microseconds], width: .narrow)))")
            return elapsed
        }

        @Test func realSizedSession() async {
            ImportSource.testBase = nil
            defer { ImportSource.testBase = ImportTests.fixtures }
            let browser = Scratch.browser()
            var bundle: ImportBundle?
            _ = time("read Dia (sidebar, history, archive)") {
                let sidebar = ImportSource.dia.sidebar()
                let profiles = ImportSource.dia.profiles
                bundle = ImportBundle(source: .dia, sidebar: sidebar,
                                      history: Dictionary(uniqueKeysWithValues: profiles.map { ($0, Import.history(from: .dia, profile: $0)) }),
                                      archive: Import.archive(from: .dia))
            }
            guard let bundle else { return }
            _ = time("migrate into Hop") { _ = browser.migrate(bundle) }
            let space = browser.currentSpace
            print("session: \(browser.spaces.count) spaces, \(browser.tabs.count) tabs, \(space.pinned.folders.count) folders")

            // Open every folder, as the worst case for the sidebar.
            for entry in space.pinned.folders { space.pinned.updateFolder(entry.id) { $0.isOpen = true } }
            let layout = SidebarLayout(pinned: space.pinned, today: space.today) { browser.tabs[$0] != nil }
            let drag = time("sidebar layout (all folders open)", repeat: 200) {
                _ = SidebarLayout(pinned: space.pinned, today: space.today) { browser.tabs[$0] != nil }
            }
            let place = time("one drag step's placement", repeat: 500) {
                _ = layout.placement(y: 600, depthHint: 1, isFolder: false)
            }
            #expect(drag + place < .milliseconds(4), "a drag step should fit well inside a frame")

            let history = browser.history(for: space.profileID)
            _ = time("history index, built once") { _ = history.search("x", limit: 1) }
            _ = time("  history search alone", repeat: 20) { _ = history.search("goo", limit: 10) }
            _ = time("  archive matching alone", repeat: 20) {
                _ = browser.archive.filter { Fuzzy.score("goo", $0.title) > 0 || Fuzzy.score("goo", URLInput.display($0.url)) > 0 }
            }
            let keystroke = time("command bar results for a keystroke", repeat: 20) {
                _ = CommandSearch.items(for: CommandBarModel(typed: "goo"), in: browser)
            }
            let complete = time("inline completion for a keystroke", repeat: 20) { _ = history.completion(for: "gi") }
            #expect(keystroke + complete < .milliseconds(30), "typing should keep up")

            _ = time("save state.json") { browser.saveNow() }
            _ = time("load state.json") { _ = Browser.load() }
        }
    }

    /// Opt in, needs the network: an icon for a site no page has shown.
    @MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["HOP_REAL_DATA"] == "1"))
    struct IconTests {
        @Test func prefetchFindsASiteIcon() async {
            _ = Scratch.folder
            let image = await Favicons.prefetch(host: "github.com")
            #expect(image != nil)
            #expect(Favicons.cached(host: "github.com") != nil)
        }

        /// Sites whose icon isn't at /favicon.ico: their home page names it.
        @Test func homePagesNameTheirIcons() async {
            _ = Scratch.folder
            for host in ["notion.so", "gmail.com"] {
                #expect(await Favicons.prefetch(host: host) != nil, "\(host)")
            }
        }

        /// The real Dia's own icons for its sidebar's sites. Prints counts only.
        @Test func diaHasIconsForItsSidebar() {
            ImportSource.testBase = nil
            defer { ImportSource.testBase = ImportTests.fixtures }
            guard let sidebar = ImportSource.dia.sidebar() else { return }
            let hosts = ImportIcons.hosts(in: sidebar)
            let icons = ImportIcons.read(.dia, hosts: hosts)
            print("Dia icons: \(icons.count) of \(hosts.count) hosts")
            #expect(icons.values.allSatisfy { NSImage(data: $0)?.isValid == true })
        }
    }
}
