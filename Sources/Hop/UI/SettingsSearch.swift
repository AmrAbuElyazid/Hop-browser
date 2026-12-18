import SwiftUI

/// The settings Settings' search finds. Their rows take their names from
/// here, so a result reads as the row it leads to. Shortcuts, passwords and
/// profiles are each one result that opens their pane: what's saved in them
/// never shows here.
///
/// Every setting is here unless it's left out on purpose: SettingsSearchTests
/// lists those, and fails for any other in AppSettings without a case of the
/// same name.
enum SettingsItem: CaseIterable, Identifiable {
    case defaultBrowser, holdToQuit, littleHop, downloadLocation, updates
    case searchEngine, completeAddresses, searchSuggestions, defaultZoom, copyOnSelect, blockAds, autoplay, pdfViewer, jsonViewer
    case archiveAfter, sleepAfter, floatVideos, peekFromPins, showsMiniPlayer, keepsMediaKeys
    case shortcuts, passwords, profiles
    case agentEnabled, agentDefaultScope, agentAllowEval, agentDeniedDomains, agentCLI, agentSkills

    var id: Self { self }

    var pane: SettingsPane {
        switch self {
        case .defaultBrowser, .holdToQuit, .littleHop, .downloadLocation, .updates: .general
        case .searchEngine, .completeAddresses, .searchSuggestions, .defaultZoom, .copyOnSelect, .blockAds, .pdfViewer, .jsonViewer, .autoplay: .browsing
        case .archiveAfter, .sleepAfter, .floatVideos, .peekFromPins, .showsMiniPlayer, .keepsMediaKeys: .tabs
        case .shortcuts: .shortcuts
        case .passwords: .passwords
        case .profiles: .profiles
        case .agentEnabled, .agentDefaultScope, .agentAllowEval, .agentDeniedDomains, .agentCLI, .agentSkills: .agents
        }
    }

    var title: String {
        switch self {
        case .defaultBrowser: "Default browser"
        case .holdToQuit: "Hold ⌘Q to quit"
        case .littleHop: "Open links from other apps in Little Hop"
        case .downloadLocation: "File download location"
        case .updates: "Updates"
        case .searchEngine: "Search engine"
        case .completeAddresses: "Complete addresses as you type"
        case .searchSuggestions: "Search suggestions"
        case .defaultZoom: "Page zoom"
        case .copyOnSelect: "Copy text as you select it"
        case .blockAds: "Block ads and trackers"
        case .pdfViewer: "Open PDFs in Hop’s viewer"
        case .jsonViewer: "Open JSON in Hop’s viewer"
        case .autoplay: "Auto-Play"
        case .archiveAfter: "Archive unpinned tabs after"
        case .sleepAfter: "Put background tabs to sleep after"
        case .floatVideos: "Float videos when you switch tabs"
        case .peekFromPins: "Open pinned tabs’ links to other sites in Peek"
        case .showsMiniPlayer: "Show audio player for background tabs"
        case .keepsMediaKeys: "Keep AirPods and media keys on a paused tab"
        case .shortcuts: "Keyboard shortcuts"
        case .passwords: "Saved passwords"
        case .profiles: "Profiles"
        case .agentEnabled: "Allow local AI agents to control Hop"
        case .agentDefaultScope: "Default scope"
        case .agentAllowEval: "Allow JavaScript evaluation by default"
        case .agentDeniedDomains: "Blocked Domains"
        case .agentCLI: "Command Line Tool"
        case .agentSkills: "Agent Skills (SKILL.md)"
        }
    }

    /// Other words people type for it.
    var keywords: String {
        switch self {
        case .defaultBrowser: "make"
        case .holdToQuit: "close exit cmd command"
        case .littleHop: "external window"
        case .downloadLocation: "downloads folder directory save ask where"
        case .updates: "version upgrade automatic automatically check install"
        case .searchEngine: "google duckduckgo bing default"
        case .completeAddresses: "autocomplete autofill url"
        case .searchSuggestions: "autocomplete privacy"
        case .defaultZoom: "size scale bigger smaller text"
        case .copyOnSelect: "clipboard selection mouse automatic automatically"
        case .blockAds: "adblock blocker tracking privacy"
        case .jsonViewer: "tree"
        case .autoplay: "autoplay video sound media"
        case .archiveAfter: "close old today"
        case .sleepAfter: "memory suspend unload discard"
        case .floatVideos: "picture in picture pip"
        case .peekFromPins: "preview"
        case .showsMiniPlayer: "music sound mini"
        case .keepsMediaKeys: "headphones play pause"
        case .shortcuts: "keys hotkeys keybindings remap"
        case .passwords: "logins keychain credentials autofill"
        case .profiles: "cookies accounts history"
        case .agentEnabled: "live mcp claude codex"
        case .agentDefaultScope: "agent space permission"
        case .agentAllowEval: "js eval script"
        case .agentDeniedDomains: "deny sites block"
        case .agentCLI: "cli terminal hop mcp"
        case .agentSkills: "claude codex"
        default: ""
        }
    }

    /// Settings with every typed word at the start of one of their own words:
    /// their name's, their pane's or a keyword. In the order Settings has them.
    static func matching(_ text: String) -> [SettingsItem] {
        let typed = words(text)
        guard !typed.isEmpty else { return [] }
        return allCases.filter { item in
            let own = words("\(item.title) \(item.pane.title) \(item.keywords)")
            return typed.allSatisfy { word in own.contains { $0.hasPrefix(word) } }
        }
    }

    private static func words(_ text: String) -> [Substring] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }
    }
}

extension View {
    /// The row search leads to for `item`, tinted while it's the result picked.
    func settingsItem(_ item: SettingsItem) -> some View {
        // Extend the highlight into the row’s padding.
        background {
            if SettingsNavigation.shared.found == item {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.indigo.opacity(0.18))
                    .padding(.horizontal, -7)
                    .padding(.vertical, -5)
            }
        }
        .id(item)
    }
}
