import AppKit
import SwiftUI

/// A key and its modifiers: what a command answers to. Kept in settings as
/// text, "shift+cmd+s".
nonisolated struct Shortcut: Hashable, Sendable {
    /// The key as typed without Shift or Option ("s", "[", "="), or a named
    /// key's character (the arrows, F1…).
    let key: Character
    let modifiers: Modifiers

    nonisolated struct Modifiers: OptionSet, Hashable, Sendable {
        let rawValue: Int
        static let control = Modifiers(rawValue: 1)
        static let option = Modifiers(rawValue: 2)
        static let shift = Modifiers(rawValue: 4)
        static let command = Modifiers(rawValue: 8)

        init(rawValue: Int) { self.rawValue = rawValue }

        init(_ flags: NSEvent.ModifierFlags) {
            var modifiers: Modifiers = []
            if flags.contains(.control) { modifiers.insert(.control) }
            if flags.contains(.option) { modifiers.insert(.option) }
            if flags.contains(.shift) { modifiers.insert(.shift) }
            if flags.contains(.command) { modifiers.insert(.command) }
            self = modifiers
        }

        /// "⌃⌥⇧⌘", in the order menus show them.
        var glyphs: String {
            (contains(.control) ? "⌃" : "") + (contains(.option) ? "⌥" : "") + (contains(.shift) ? "⇧" : "") + (contains(.command) ? "⌘" : "")
        }
    }

    init(_ key: Character, _ modifiers: Modifiers) {
        self.key = Character(key.lowercased())
        self.modifiers = modifiers
    }

    // MARK: Named keys

    private struct Named {
        let name: String
        let key: Character
        let glyph: String
        let keyCode: UInt16
    }

    /// Keys with no character of their own to show, by the name they're written with.
    private static let named: [Named] = {
        func function(_ code: Int) -> Character { Character(UnicodeScalar(code)!) }
        var keys: [Named] = [
            Named(name: "return", key: "\r", glyph: "↩", keyCode: 36),
            Named(name: "tab", key: "\t", glyph: "⇥", keyCode: 48),
            Named(name: "space", key: " ", glyph: "Space", keyCode: 49),
            Named(name: "delete", key: "\u{7f}", glyph: "⌫", keyCode: 51),
            Named(name: "escape", key: "\u{1b}", glyph: "⎋", keyCode: 53),
            Named(name: "forwarddelete", key: function(NSDeleteFunctionKey), glyph: "⌦", keyCode: 117),
            Named(name: "up", key: function(NSUpArrowFunctionKey), glyph: "↑", keyCode: 126),
            Named(name: "down", key: function(NSDownArrowFunctionKey), glyph: "↓", keyCode: 125),
            Named(name: "left", key: function(NSLeftArrowFunctionKey), glyph: "←", keyCode: 123),
            Named(name: "right", key: function(NSRightArrowFunctionKey), glyph: "→", keyCode: 124),
            Named(name: "home", key: function(NSHomeFunctionKey), glyph: "↖", keyCode: 115),
            Named(name: "end", key: function(NSEndFunctionKey), glyph: "↘", keyCode: 119),
            Named(name: "pageup", key: function(NSPageUpFunctionKey), glyph: "⇞", keyCode: 116),
            Named(name: "pagedown", key: function(NSPageDownFunctionKey), glyph: "⇟", keyCode: 121),
        ]
        let functionCodes: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
        for (index, code) in functionCodes.enumerated() {
            keys.append(Named(name: "f\(index + 1)", key: function(NSF1FunctionKey + index), glyph: "F\(index + 1)", keyCode: code))
        }
        return keys
    }()

    private var namedKey: Named? { Self.named.first { $0.key == key } }

    /// F1 to F20, which work as shortcuts on their own.
    var isFunctionKey: Bool { namedKey?.name.hasPrefix("f") == true }

    // MARK: Text

    /// As kept in settings: "ctrl+opt+shift+cmd+" and the key or its name.
    var text: String {
        var parts: [String] = []
        if modifiers.contains(.control) { parts.append("ctrl") }
        if modifiers.contains(.option) { parts.append("opt") }
        if modifiers.contains(.shift) { parts.append("shift") }
        if modifiers.contains(.command) { parts.append("cmd") }
        parts.append(namedKey?.name ?? String(key))
        return parts.joined(separator: "+")
    }

    init?(text: String) {
        var rest = Substring(text.lowercased())
        var modifiers: Modifiers = []
        let prefixes: [(String, Modifiers)] = [("ctrl+", .control), ("opt+", .option), ("shift+", .shift), ("cmd+", .command)]
        var found = true
        while found {
            found = false
            for (prefix, modifier) in prefixes where rest.hasPrefix(prefix) && rest.count > prefix.count {
                modifiers.insert(modifier)
                rest = rest.dropFirst(prefix.count)
                found = true
            }
        }
        if let named = Self.named.first(where: { $0.name == rest }) {
            self.init(named.key, modifiers)
        } else if rest.count == 1, let key = rest.first {
            self.init(key, modifiers)
        } else {
            return nil
        }
    }

    /// As menus show it: "⇧⌘S".
    var glyphs: String {
        modifiers.glyphs + (namedKey?.glyph ?? String(key).uppercased())
    }

    // MARK: AppKit and SwiftUI

    var keyboardShortcut: KeyboardShortcut {
        var eventModifiers: EventModifiers = []
        if modifiers.contains(.control) { eventModifiers.insert(.control) }
        if modifiers.contains(.option) { eventModifiers.insert(.option) }
        if modifiers.contains(.shift) { eventModifiers.insert(.shift) }
        if modifiers.contains(.command) { eventModifiers.insert(.command) }
        let equivalent: KeyEquivalent = switch namedKey?.name {
        case "return": .return
        case "tab": .tab
        case "space": .space
        case "delete": .delete
        case "escape": .escape
        case "forwarddelete": .deleteForward
        case "up": .upArrow
        case "down": .downArrow
        case "left": .leftArrow
        case "right": .rightArrow
        case "home": .home
        case "end": .end
        case "pageup": .pageUp
        case "pagedown": .pageDown
        default: KeyEquivalent(key)
        }
        return KeyboardShortcut(equivalent, modifiers: eventModifiers)
    }

    /// The shortcut a key press makes, whatever the keyboard layout: the
    /// key as it is with ⌘ held, which is how menus match it.
    init?(event: NSEvent) {
        guard event.type == .keyDown || event.type == .keyUp else { return nil }
        let modifiers = Modifiers(event.modifierFlags)
        // The keypad's Enter is Return.
        let code = event.keyCode == 76 ? 36 : event.keyCode
        if let named = Self.named.first(where: { $0.keyCode == code }) {
            self.init(named.key, modifiers)
            return
        }
        guard let typed = event.characters(byApplyingModifiers: .command) ?? event.charactersIgnoringModifiers,
              typed.count == 1, let key = typed.first, !key.isNewline else { return nil }
        self.init(key, modifiers)
    }
}

// MARK: - Commands

/// Every command a shortcut can be set for in Settings › Shortcuts.
nonisolated enum ShortcutAction: String, CaseIterable, Identifiable, Sendable {
    // Windows and sidebar
    case toggleSidebar, newWindow, newPrivateWindow, newSpace, editSpace, library
    // Tabs
    case newTab, openLocation, closeTab, reopenClosedTab, nextTab, previousTab, pinTab, newFolder, copyURL, archiveToday
    // Page
    case back, forward, reload, reader, translate, floatVideo, cast, find, findNext, findPrevious
    case zoomIn, zoomOut, actualSize, savePage, print
    // Split view
    case openSplit, separateSplit, swapPanes, focusPreviousPane, focusNextPane, equalizePanes
    // Develop
    case webInspector, javaScriptConsole, inspectElement, viewSource, reloadIgnoringCache

    var id: String { rawValue }

    nonisolated enum Group: String, CaseIterable, Identifiable, Sendable {
        case windows, tabs, page, split, develop
        var id: String { rawValue }
        var title: String {
            switch self {
            case .windows: "Sidebar and Windows"
            case .tabs: "Tabs"
            case .page: "Page"
            case .split: "Split View"
            case .develop: "Develop"
            }
        }
        var actions: [ShortcutAction] { ShortcutAction.allCases.filter { $0.group == self } }
    }

    var group: Group {
        switch self {
        case .toggleSidebar, .newWindow, .newPrivateWindow, .newSpace, .editSpace, .library: .windows
        case .newTab, .openLocation, .closeTab, .reopenClosedTab, .nextTab, .previousTab, .pinTab, .newFolder, .copyURL, .archiveToday: .tabs
        case .back, .forward, .reload, .reader, .translate, .floatVideo, .cast, .find, .findNext, .findPrevious,
             .zoomIn, .zoomOut, .actualSize, .savePage, .print: .page
        case .openSplit, .separateSplit, .swapPanes, .focusPreviousPane, .focusNextPane, .equalizePanes: .split
        case .webInspector, .javaScriptConsole, .inspectElement, .viewSource, .reloadIgnoringCache: .develop
        }
    }

    var title: String {
        switch self {
        case .toggleSidebar: "Show or Hide Sidebar"
        case .newWindow: "New Window"
        case .newPrivateWindow: "New Private Window"
        case .newSpace: "New Space"
        case .editSpace: "Edit Current Space"
        case .library: "Show Library"
        case .newTab: "New Tab"
        case .openLocation: "Open Location"
        case .closeTab: "Close Tab"
        case .reopenClosedTab: "Reopen Closed Tab"
        case .nextTab: "Next Tab"
        case .previousTab: "Previous Tab"
        case .pinTab: "Pin or Unpin Tab"
        case .newFolder: "New Folder"
        case .copyURL: "Copy Link"
        case .archiveToday: "Archive Today’s Tabs"
        case .back: "Back"
        case .forward: "Forward"
        case .reload: "Reload Page"
        case .reader: "Show or Hide Reader"
        case .translate: "Translate Page"
        case .floatVideo: "Float Video"
        case .cast: "Cast"
        case .find: "Find"
        case .findNext: "Find Next"
        case .findPrevious: "Find Previous"
        case .zoomIn: "Zoom In"
        case .zoomOut: "Zoom Out"
        case .actualSize: "Actual Size"
        case .savePage: "Save Page As"
        case .print: "Print"
        case .openSplit: "Open in Split View"
        case .separateSplit: "Separate Tab"
        case .swapPanes: "Swap Panes"
        case .focusPreviousPane: "Focus Previous Pane"
        case .focusNextPane: "Focus Next Pane"
        case .equalizePanes: "Equalize Panes"
        case .webInspector: "Show Web Inspector"
        case .javaScriptConsole: "Show JavaScript Console"
        case .inspectElement: "Inspect Element"
        case .viewSource: "View Page Source"
        case .reloadIgnoringCache: "Reload Ignoring Cache"
        }
    }

    var defaultShortcut: Shortcut? {
        let command: Shortcut.Modifiers = .command
        let commandShift: Shortcut.Modifiers = [.command, .shift]
        let commandOption: Shortcut.Modifiers = [.command, .option]
        let controlShift: Shortcut.Modifiers = [.control, .shift]
        switch self {
        case .toggleSidebar: return Shortcut("s", command)
        case .newWindow: return Shortcut("n", command)
        case .newPrivateWindow: return Shortcut("n", commandShift)
        case .newSpace: return Shortcut("n", [.command, .control])
        case .library: return Shortcut("y", command)
        case .newTab: return Shortcut("t", command)
        case .openLocation: return Shortcut("l", command)
        case .closeTab: return Shortcut("w", command)
        case .reopenClosedTab: return Shortcut("t", commandShift)
        case .nextTab: return Shortcut("]", commandShift)
        case .previousTab: return Shortcut("[", commandShift)
        case .pinTab: return Shortcut("d", command)
        case .newFolder: return Shortcut("n", commandOption)
        case .copyURL: return Shortcut("c", commandShift)
        case .back: return Shortcut("[", command)
        case .forward: return Shortcut("]", command)
        case .reload: return Shortcut("r", command)
        case .reader: return Shortcut("r", commandShift)
        case .floatVideo: return Shortcut("p", commandShift)
        case .find: return Shortcut("f", command)
        case .findNext: return Shortcut("g", command)
        case .findPrevious: return Shortcut("g", commandShift)
        case .zoomIn: return Shortcut("=", command)
        case .zoomOut: return Shortcut("-", command)
        case .actualSize: return Shortcut("0", command)
        case .savePage: return Shortcut("s", commandShift)
        case .print: return Shortcut("p", command)
        case .openSplit: return Shortcut("=", controlShift)
        case .separateSplit: return Shortcut("-", controlShift)
        case .swapPanes: return Shortcut("\\", controlShift)
        case .focusPreviousPane: return Shortcut("[", controlShift)
        case .focusNextPane: return Shortcut("]", controlShift)
        case .webInspector: return Shortcut("i", commandOption)
        case .javaScriptConsole: return Shortcut("j", commandOption)
        case .inspectElement: return Shortcut("c", commandOption)
        case .viewSource: return Shortcut("u", commandOption)
        case .reloadIgnoringCache: return Shortcut("r", commandOption)
        case .editSpace, .archiveToday, .translate, .cast, .equalizePanes: return nil
        }
    }

    /// Run by Hop before the page sees the key (see ReservedShortcuts): the
    /// shortcuts that run the browser itself, as in Chrome.
    var isReserved: Bool {
        switch self {
        case .toggleSidebar, .newTab, .openLocation, .closeTab, .reopenClosedTab, .nextTab, .previousTab, .back, .forward,
             .openSplit, .separateSplit, .swapPanes, .focusPreviousPane, .focusNextPane: true
        default: false
        }
    }
}

// MARK: - The user's shortcuts

/// Each command's shortcut: its default, or what the user set in its place.
nonisolated struct ShortcutMap: Equatable, Sendable {
    /// What differs from the defaults: a command's id to its shortcut's
    /// text, or "" for none. As kept in settings.
    var changes: [String: String]

    init(changes: [String: String] = [:]) {
        // Changes to commands Hop no longer has, or that can't be read, are dropped.
        self.changes = changes.filter { id, text in
            ShortcutAction(rawValue: id) != nil && (text.isEmpty || Shortcut(text: text) != nil)
        }
    }

    func shortcut(for action: ShortcutAction) -> Shortcut? {
        guard let text = changes[action.rawValue] else { return action.defaultShortcut }
        return Shortcut(text: text)
    }

    /// The command with this shortcut, if any.
    func action(for shortcut: Shortcut) -> ShortcutAction? {
        ShortcutAction.allCases.first { self.shortcut(for: $0) == shortcut }
    }

    func isChanged(_ action: ShortcutAction) -> Bool {
        shortcut(for: action) != action.defaultShortcut
    }

    /// Gives the command this shortcut (nil for none), taking it from the
    /// command that had it. Returns that command.
    @discardableResult
    mutating func set(_ shortcut: Shortcut?, for action: ShortcutAction) -> ShortcutAction? {
        var other: ShortcutAction?
        if let shortcut, let owner = self.action(for: shortcut), owner != action {
            other = owner
            write(nil, for: owner)
        }
        write(shortcut, for: action)
        return other
    }

    private mutating func write(_ shortcut: Shortcut?, for action: ShortcutAction) {
        if shortcut == action.defaultShortcut {
            changes[action.rawValue] = nil
        } else {
            changes[action.rawValue] = shortcut?.text ?? ""
        }
    }

    /// Why this shortcut can't be any command's, or nil if it can.
    static func problem(with shortcut: Shortcut) -> String? {
        if let fixed = FixedShortcut.all.first(where: { $0.shortcut == shortcut }) {
            return "\(shortcut.glyphs) is \(fixed.title)"
        }
        // Without ⌘ or ⌃ a key types text.
        if !shortcut.modifiers.contains(.command), !shortcut.modifiers.contains(.control), !shortcut.isFunctionKey {
            return "Use ⌘ or ⌃ with it"
        }
        return nil
    }
}

/// Shortcuts that stay as they are: the numbered ones, editing, and macOS's own.
nonisolated struct FixedShortcut: Sendable {
    let shortcut: Shortcut
    let title: String

    static let all: [FixedShortcut] = {
        func make(_ key: Character, _ modifiers: Shortcut.Modifiers, _ title: String) -> FixedShortcut {
            FixedShortcut(shortcut: Shortcut(key, modifiers), title: title)
        }
        var all: [FixedShortcut] = [
            make("q", .command, "Quit Hop"),
            make(",", .command, "Settings"),
            make("\t", .control, "the tab switcher"),
            make("\t", [.control, .shift], "the tab switcher"),
            make("h", .command, "Hide Hop"),
            make("h", [.command, .option], "Hide Others"),
            make("m", .command, "Minimize"),
            make("`", .command, "macOS’s next window"),
            make("\t", .command, "macOS’s app switcher"),
            make(" ", .command, "Spotlight"),
            make(" ", [.command, .control], "Emoji & Symbols"),
            make("f", [.command, .control], "Full Screen"),
            make("q", [.command, .control], "Lock Screen"),
            make("q", [.command, .shift], "Log Out"),
            make("q", [.command, .shift, .option], "Log Out"),
            make("q", [.command, .option], "Quit and Keep Windows"),
            make("x", .command, "Cut"),
            make("c", .command, "Copy"),
            make("v", .command, "Paste"),
            make("a", .command, "Select All"),
            make("z", .command, "Undo"),
            make("z", [.command, .shift], "Redo"),
            make("3", [.command, .shift], "a screenshot"),
            make("4", [.command, .shift], "a screenshot"),
            make("5", [.command, .shift], "a screenshot"),
        ]
        for n in 1...9 {
            all.append(make(Character(String(n)), .command, n == 9 ? "Last Tab" : "Tab \(n)"))
            all.append(make(Character(String(n)), .control, "Space \(n)"))
        }
        for n in 1...SplitRecord.maxPanes {
            all.append(make(Character(String(n)), [.control, .shift], "Focus Pane \(n)"))
        }
        return all
    }()

    /// The fixed families, as Settings › Shortcuts lists them.
    static let families: [(title: String, glyphs: String)] = [
        ("Go to Tab 1–8, or the Last Tab", "⌘1 – ⌘9"),
        ("Go to Space 1–9", "⌃1 – ⌃9"),
        ("Focus Split Pane 1–\(SplitRecord.maxPanes)", "⌃⇧1 – ⌃⇧\(SplitRecord.maxPanes)"),
        ("Switch to a Recent Tab", "⌃⇥"),
        ("Quit Hop (hold, or press twice)", "⌘Q"),
        ("Settings", "⌘,"),
    ]
}

/// The shortcuts in use, for menus and the hints that name them. The first
/// window's library keeps them in its settings and passes each change here.
@Observable
final class Shortcuts {
    static let shared = Shortcuts()

    private(set) var map = ShortcutMap()

    func load(_ changes: [String: String]) {
        let map = ShortcutMap(changes: changes)
        if map != self.map { self.map = map }
    }

    func shortcut(for action: ShortcutAction) -> Shortcut? { map.shortcut(for: action) }

    /// "⇧⌘S", or "" for a command without one.
    func glyphs(for action: ShortcutAction) -> String { map.shortcut(for: action)?.glyphs ?? "" }

    /// A hint naming the command's shortcut: "Hide Sidebar (⌘S)".
    func help(_ text: String, _ action: ShortcutAction) -> String {
        let glyphs = glyphs(for: action)
        return glyphs.isEmpty ? text : "\(text) (\(glyphs))"
    }
}

extension View {
    /// The shortcut the command has in Settings › Shortcuts.
    func shortcut(_ action: ShortcutAction) -> some View {
        keyboardShortcut(Shortcuts.shared.shortcut(for: action)?.keyboardShortcut)
    }
}
