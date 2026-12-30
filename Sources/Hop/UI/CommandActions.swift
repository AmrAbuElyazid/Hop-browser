import SwiftUI

/// Things the command bar can do, found by typing what they're called.
enum CommandAction: String, CaseIterable {
    case newWindow, newPrivateWindow, newSpace, newFolder, archiveTab, pinTab, addToFavorites, copyURL
    case toggleSidebar, reader, savePage, printPage, cast, translate, viewSource, floatVideo
    case openSplit, separateSplit, swapPanes, reopenClosed, clearToday, moveOver, library, settings, makeDefaultBrowser

    var title: String {
        switch self {
        case .newWindow: "New Window"
        case .newPrivateWindow: "New Private Window"
        case .newSpace: "New Space"
        case .newFolder: "New Folder"
        case .archiveTab: "Archive Tab"
        case .pinTab: "Pin or Unpin Tab"
        case .addToFavorites: "Add Tab to Favorites"
        case .copyURL: "Copy Link"
        case .toggleSidebar: "Toggle Sidebar"
        case .reader: "Reader"
        case .savePage: "Save Page As"
        case .printPage: "Print"
        case .cast: "Cast"
        case .translate: "Translate Page"
        case .viewSource: "View Page Source"
        case .floatVideo: "Float Video"
        case .openSplit: "Open in Split View"
        case .separateSplit: "Separate Tab"
        case .swapPanes: "Swap Split Panes"
        case .reopenClosed: "Reopen Closed Tab"
        case .clearToday: "Archive Today’s Tabs"
        case .moveOver: "Move Over from Dia or Arc"
        case .library: "Library: Archive and History"
        case .settings: "Settings"
        case .makeDefaultBrowser: "Make Hop the Default Browser"
        }
    }

    /// What it was called before. Typed, it finds the command just as its name does.
    private var formerNames: [String] {
        switch self {
        case .copyURL: ["Copy URL"]
        case .separateSplit: ["Separate Split View", "Separate Tabs"]
        default: []
        }
    }

    /// Other words people type for it.
    var keywords: String {
        switch self {
        case .newPrivateWindow: "incognito private"
        case .archiveTab: "close"
        case .copyURL: "link address"
        case .toggleSidebar: "hide show"
        case .reader: "read article"
        case .savePage: "download web archive pdf"
        case .printPage: "paper pdf"
        case .cast: "airplay tv mirror screen chromecast"
        case .translate: "language english show original"
        case .viewSource: "html code"
        case .floatVideo: "picture in picture pip"
        case .openSplit: "split side by side pane"
        case .separateSplit: "close split unsplit"
        case .swapPanes: "flip switch split"
        case .clearToday: "clear"
        case .moveOver: "import migrate"
        case .library: "archived history"
        case .settings: "preferences shortcuts keyboard"
        case .makeDefaultBrowser: "default browser links"
        default: ""
        }
    }

    var symbol: String {
        switch self {
        case .newWindow: "macwindow.badge.plus"
        case .newPrivateWindow: "eye.slash"
        case .newSpace: "square.stack"
        case .newFolder: "folder.badge.plus"
        case .archiveTab, .clearToday: "archivebox"
        case .pinTab: "pin"
        case .addToFavorites: "star"
        case .copyURL: "link"
        case .toggleSidebar: "sidebar.left"
        case .reader: "doc.plaintext"
        case .savePage: "square.and.arrow.down"
        case .printPage: "printer"
        case .cast: "airplayvideo"
        case .translate: "translate"
        case .viewSource: "chevron.left.forwardslash.chevron.right"
        case .floatVideo: "pip"
        case .openSplit, .separateSplit: "rectangle.split.2x1"
        case .swapPanes: "arrow.left.arrow.right"
        case .reopenClosed: "arrow.uturn.backward"
        case .moveOver: "square.and.arrow.down"
        case .library: "clock"
        case .settings: "gearshape"
        case .makeDefaultBrowser: "checkmark.seal"
        }
    }

    var shortcut: String {
        if self == .settings { return "⌘," }
        return shortcutAction.map { Shortcuts.shared.glyphs(for: $0) } ?? ""
    }

    /// The same command in the menus, whose shortcut it shows.
    private var shortcutAction: ShortcutAction? {
        switch self {
        case .newWindow: .newWindow
        case .newPrivateWindow: .newPrivateWindow
        case .newSpace: .newSpace
        case .newFolder: .newFolder
        case .pinTab: .pinTab
        case .copyURL: .copyURL
        case .toggleSidebar: .toggleSidebar
        case .reader: .reader
        case .savePage: .savePage
        case .printPage: .print
        case .cast: .cast
        case .translate: .translate
        case .viewSource: .viewSource
        case .floatVideo: .floatVideo
        case .openSplit: .openSplit
        case .separateSplit: .separateSplit
        case .swapPanes: .swapPanes
        case .reopenClosed: .reopenClosedTab
        case .clearToday: .archiveToday
        case .library: .library
        case .archiveTab, .addToFavorites, .moveOver, .settings, .makeDefaultBrowser: nil
        }
    }

    /// Whether it makes sense right now.
    func available(in browser: Browser) -> Bool {
        let tab = browser.selectedTab
        // In a Little Hop window, a tab action would reach the hidden main window's tab.
        if browser.activeLittleID != nil, [.archiveTab, .pinTab, .addToFavorites, .openSplit, .separateSplit, .swapPanes, .clearToday].contains(self) {
            return false
        }
        switch self {
        case .newSpace, .moveOver: return !browser.isPrivate
        case .makeDefaultBrowser: return !DefaultBrowser.shared.isDefault
        case .archiveTab: return tab.map { !$0.isPinned && !browser.isFavorite($0) } ?? false
        case .pinTab: return tab?.url != nil
        case .addToFavorites: return !browser.isPrivate && tab.map { !browser.isFavorite($0) && $0.url != nil } ?? false
        case .copyURL: return browser.pageTab?.url != nil
        case .savePage, .cast: return browser.pageTab?.webView != nil
        case .printPage: return browser.frontWebView != nil
        // A PDF has no page to translate or source to show.
        case .translate, .viewSource: return browser.pageTab.map { $0.webView != nil && $0.pdfName == nil } ?? false
        case .reader: return browser.pageTab?.readerAvailable == true || browser.reader != nil
        case .openSplit: return tab != nil
        case .separateSplit, .swapPanes: return browser.visibleSplit != nil
        case .clearToday: return !browser.currentSpace.today.isEmpty
        default: return true
        }
    }

    /// What's typed is most of the command's name, from its start.
    func isNamed(by text: String) -> Bool {
        let typed = text.lowercased().trimmingCharacters(in: .whitespaces)
        let name = title.lowercased()
        // "Library: Archive and History" is called "Library".
        let short = name.split(separator: ":").first.map(String.init) ?? name
        return ([name, short] + formerNames.map { $0.lowercased() }).contains { $0.hasPrefix(typed) && Double(typed.count) >= Double($0.count) * 0.6 }
    }

    /// Commands matching what's typed, best first.
    static func matching(_ text: String, in browser: Browser) -> [CommandAction] {
        guard text.count >= 2 else { return [] }
        return allCases.filter { $0.available(in: browser) }
            .map { action in
                let names = ([action.title] + action.formerNames).map { Fuzzy.score(text, $0) }
                return (action, max(names.max() ?? 0, Fuzzy.score(text, action.keywords) * 0.8))
            }
            .filter { $0.1 >= 10 }   // a real match, not scattered letters
            .sorted { $0.1 > $1.1 }
            .prefix(4)   // "new" has four
            .map(\.0)
    }
}
