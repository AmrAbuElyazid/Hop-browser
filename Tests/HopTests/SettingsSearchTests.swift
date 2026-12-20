import Testing
@testable import Hop

/// What Settings' search finds.
@MainActor @Suite struct SettingsSearchTests {
        @Test func findsSettingsByNameKeywordAndPane() {
            #expect(SettingsItem.matching("trackers") == [.blockAds])
            #expect(SettingsItem.matching("pip") == [.floatVideos])
            #expect(SettingsItem.matching("profiles") == [.profiles])
            let tabs = SettingsItem.matching("tabs")
            #expect(SettingsItem.allCases.filter { $0.pane == .tabs }.allSatisfy(tabs.contains))
        }

        @Test func everyTypedWordMustStartOneOfTheSettingsWords() {
            #expect(SettingsItem.matching("  VIDEO flo ") == [.floatVideos])
            #expect(SettingsItem.matching("float trackers").isEmpty)
            // "ad" is in "loads" and "shadow", but starts "ads" and "addresses".
            #expect(SettingsItem.matching("ad") == [.completeAddresses, .blockAds])
            #expect(SettingsItem.matching("vidéo").contains(.floatVideos))
        }

        @Test func everySettingIsFoundUnlessLeftOutOnPurpose() {
            // Not in Settings: dragged, changed in Reader, or kept by Hop for itself.
            // The folder picked for downloads is part of downloadLocation's row.
            let leftOut: Set = ["sidebarWidth", "readerFontSize", "agentProfileID", "downloadFolder"]
            let stored = Set(Mirror(reflecting: AppSettings()).children.compactMap(\.label))
            let found = Set(SettingsItem.allCases.map { "\($0)" })
            let missing = stored.subtracting(leftOut).subtracting(found)
            #expect(missing.isEmpty, "Add \(missing.sorted()) to SettingsItem so search finds them, or to leftOut")
        }

        @Test func nothingTypedFindsNothing() {
            #expect(SettingsItem.matching("").isEmpty)
            #expect(SettingsItem.matching(" ⌘ ").isEmpty)
        }

        @Test func pickingAResultOpensItsPaneUntilTheSearchChanges() {
            let navigation = SettingsNavigation()
            navigation.search = "json"
            navigation.open(.jsonViewer)
            #expect(navigation.pane == .browsing)
            #expect(navigation.found == .jsonViewer)
            navigation.search = ""
            #expect(navigation.pane == .browsing)
            #expect(navigation.found == nil)
        }
    }
