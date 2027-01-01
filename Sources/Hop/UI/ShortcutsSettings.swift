import AppKit
import SwiftUI

/// Settings › Shortcuts: every command's shortcut, each one changeable.
/// Click one and press the keys; a shortcut another command had moves over.
struct ShortcutsSettings: View {
    @Environment(Browser.self) private var browser
    @State private var search = ""
    /// What the last change did to another command: "Was Copy Link’s".
    @State private var note: (action: ShortcutAction, text: String)?
    private let recorder = ShortcutRecorder.shared

    var body: some View {
        let map = ShortcutMap(changes: browser.settings.shortcuts)
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        SettingsForm {
            Section {
                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Search", text: $search, prompt: Text("Search shortcuts"))
                            .textFieldStyle(.plain)
                            .labelsHidden()
                            .testLabel("shortcut-search")
                        if !search.isEmpty {
                            Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 7, style: .continuous))
                    Button("Restore Defaults") {
                        recorder.stop()
                        browser.settings.shortcuts = [:]
                        note = nil
                    }
                    .disabled(map.changes.isEmpty)
                }
            } footer: {
                Text("Click a shortcut, then press the keys you want. ⌫ removes it; Esc leaves it as it was.")
                    .foregroundStyle(.secondary)
            }
            ForEach(ShortcutAction.Group.allCases) { group in
                let actions = group.actions.filter { matches($0, query, map) }
                if !actions.isEmpty {
                    Section(group.title) {
                        ForEach(actions) { action in
                            ShortcutRow(action: action, shortcut: map.shortcut(for: action), changed: map.isChanged(action),
                                        note: note?.action == action ? note?.text : nil) { shortcut in
                                assign(shortcut, to: action)
                            }
                        }
                    }
                }
            }
            let fixed = FixedShortcut.families.filter { query.isEmpty || $0.title.lowercased().contains(query) }
            if !fixed.isEmpty {
                Section {
                    ForEach(fixed, id: \.title) { family in
                        LabeledContent(family.title) {
                            KeysLabel(text: family.glyphs, style: .fixed)
                        }
                    }
                } header: {
                    Text("Always")
                } footer: {
                    Text("These stay as they are, like macOS’s own: ⌘C, ⌘V, ⌘H, ⌘M and the rest.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onDisappear { recorder.stop() }
    }

    private func matches(_ action: ShortcutAction, _ query: String, _ map: ShortcutMap) -> Bool {
        guard !query.isEmpty else { return true }
        return action.title.lowercased().contains(query)
            || action.group.title.lowercased().contains(query)
            || (map.shortcut(for: action)?.glyphs.lowercased().contains(query) ?? false)
    }

    private func assign(_ shortcut: Shortcut?, to action: ShortcutAction) {
        var map = ShortcutMap(changes: browser.settings.shortcuts)
        let taken = map.set(shortcut, for: action)
        browser.settings.shortcuts = map.changes
        note = taken.map { (action, "Taken from “\($0.title)”, which now has none") }
    }
}

private struct ShortcutRow: View {
    let action: ShortcutAction
    let shortcut: Shortcut?
    let changed: Bool
    let note: String?
    let onChange: (Shortcut?) -> Void
    private let recorder = ShortcutRecorder.shared

    var body: some View {
        let problem = recorder.action == action ? recorder.problem : nil
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(action.title)
                if let message = problem ?? note {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(problem != nil ? Color.red : Color.secondary)
                }
            }
            Spacer(minLength: 8)
            if changed {
                Button { onChange(action.defaultShortcut) } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(action.defaultShortcut.map { "Back to \($0.glyphs)" } ?? "Back to none")
            }
            ShortcutField(action: action, shortcut: shortcut, onChange: onChange)
        }
    }
}

/// A shortcut, clicked to record another in its place.
private struct ShortcutField: View {
    let action: ShortcutAction
    let shortcut: Shortcut?
    let onChange: (Shortcut?) -> Void
    private let recorder = ShortcutRecorder.shared

    var body: some View {
        let recording = recorder.action == action
        Button { recorder.toggle(action, onRecord: onChange) } label: {
            if recording {
                KeysLabel(text: recorder.held.isEmpty ? "Type Shortcut" : recorder.held, style: .recording)
            } else if let shortcut {
                KeysLabel(text: shortcut.glyphs, style: .set)
            } else {
                KeysLabel(text: "Add Shortcut", style: .empty)
            }
        }
        .buttonStyle(.plain)
        .help(recording ? "Press the keys, or Esc to leave it" : "Click to change")
        .accessibilityLabel("\(action.title) shortcut")
        .accessibilityValue(shortcut?.glyphs ?? "none")
        .testLabel("shortcut-\(action.rawValue)")
    }
}

/// Keys in a rounded box, as the shortcut fields show them.
private struct KeysLabel: View {
    enum Style { case set, empty, recording, fixed }
    let text: String
    let style: Style

    var body: some View {
        Text(text)
            .font(.system(size: style == .empty || text.count > 8 ? 11.5 : 12.5, weight: .medium, design: .rounded))
            .foregroundStyle(style == .empty ? AnyShapeStyle(.tertiary) : style == .fixed ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
            .lineLimit(1)
            .frame(minWidth: 92)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(style == .recording ? AnyShapeStyle(Color.accentColor.opacity(0.14))
                          : style == .fixed ? AnyShapeStyle(Color.clear) : AnyShapeStyle(.quaternary.opacity(0.6)))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(style == .recording ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.separator),
                                  lineWidth: style == .recording ? 1.5 : 0.5)
                    .opacity(style == .fixed ? 0 : 1)
            )
            .contentShape(Rectangle())
    }
}

/// Recording a shortcut: the next keys pressed, anywhere in Hop, are the
/// shortcut, and run nothing.
@Observable
final class ShortcutRecorder {
    static let shared = ShortcutRecorder()

    /// The command being given a shortcut.
    private(set) var action: ShortcutAction?
    /// The modifiers held so far ("⌃⇧").
    private(set) var held = ""
    /// Why the keys just pressed can't be a shortcut.
    private(set) var problem: String?

    var isRecording: Bool { action != nil }

    @ObservationIgnored private var onRecord: ((Shortcut?) -> Void)?
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var resign: Any?
    /// The field a click just stopped, so the same click doesn't start it again.
    @ObservationIgnored private var stoppedByClick: (action: ShortcutAction, at: Date)?

    func toggle(_ action: ShortcutAction, onRecord: @escaping (Shortcut?) -> Void) {
        if self.action == action { return stop() }
        if let stopped = stoppedByClick, stopped.action == action, Date().timeIntervalSince(stopped.at) < 0.6 {
            stoppedByClick = nil
            return
        }
        stop()
        self.action = action
        self.onRecord = onRecord
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown]) { event in
            let swallowed = MainActor.assumeIsolated { ShortcutRecorder.shared.take(event) }
            return swallowed ? nil : event
        }
        // Left on, it would take the first keys pressed on coming back.
        resign = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ShortcutRecorder.shared.stop() }
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let resign { NotificationCenter.default.removeObserver(resign) }
        resign = nil
        onRecord = nil
        if action != nil { action = nil }
        if !held.isEmpty { held = "" }
        if problem != nil { problem = nil }
    }

    /// Whether the event was the recording's, and so goes no further.
    private func take(_ event: NSEvent) -> Bool {
        switch event.type {
        case .flagsChanged:
            held = Shortcut.Modifiers(event.modifierFlags).glyphs
            return false
        case .leftMouseDown, .rightMouseDown:
            if let action { stoppedByClick = (action, Date()) }
            stop()
            return false
        case .keyDown:
            let bare = event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
            if bare, event.keyCode == 53 {   // Esc: as it was
                stop()
                return true
            }
            if bare, event.keyCode == 51 || event.keyCode == 117 {   // ⌫ or ⌦: none
                record(nil)
                return true
            }
            guard let shortcut = Shortcut(event: event) else { return true }
            if let problem = ShortcutMap.problem(with: shortcut) {
                self.problem = problem
                NSSound.beep()
                return true
            }
            record(shortcut)
            return true
        default:
            return false
        }
    }

    private func record(_ shortcut: Shortcut?) {
        let onRecord = onRecord
        stop()
        onRecord?(shortcut)
    }
}
