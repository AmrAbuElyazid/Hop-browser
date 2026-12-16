import SwiftUI

/// The panes of Settings, down its sidebar.
enum SettingsPane: String, CaseIterable, Identifiable {
    case general, browsing, tabs, shortcuts, passwords, profiles, agents

    // Itself, so the sidebar's selection is a pane.
    var id: Self { self }

    var title: String {
        switch self {
        case .general: "General"
        case .browsing: "Browsing"
        case .tabs: "Tabs"
        case .shortcuts: "Shortcuts"
        case .passwords: "Passwords"
        case .profiles: "Profiles"
        case .agents: "Agents"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape.fill"
        case .browsing: "globe"
        case .tabs: "square.on.square.fill"
        case .shortcuts: "command"
        case .passwords: "key.fill"
        case .profiles: "person.2.fill"
        case .agents: "sparkles"
        }
    }

    var tint: Color {
        switch self {
        case .general: .gray
        case .browsing: .blue
        case .tabs: .orange
        case .shortcuts: .indigo
        case .passwords: .yellow
        case .profiles: .teal
        case .agents: .purple
        }
    }
}

/// Which pane Settings shows; kept while Hop runs, so it opens where it was.
@Observable
final class SettingsNavigation {
    static let shared = SettingsNavigation()
    var pane: SettingsPane = .general
}

struct SettingsView: View {
    private let navigation = SettingsNavigation.shared

    var body: some View {
        NavigationSplitView {
            List(SettingsPane.allCases, selection: Binding<SettingsPane?>(
                get: { navigation.pane }, set: { if let pane = $0 { navigation.pane = pane } })) { pane in
                Label { Text(pane.title) } icon: { PaneIcon(pane: pane) }
                    .testLabel("pane-\(pane.rawValue)")
            }
            .navigationSplitViewColumnWidth(190)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            Group {
                switch navigation.pane {
                case .general: GeneralSettings()
                case .browsing: BrowsingSettings()
                case .tabs: TabsSettings()
                case .shortcuts: ShortcutsSettings()
                case .passwords: PasswordsSettings()
                case .profiles: ProfilesSettings()
                case .agents: AgentsSettings()
                }
            }
            .navigationTitle(navigation.pane.title)
        }
        .frame(width: 760, height: 560)
    }
}

/// A pane's icon: its symbol on a tile of its colour, as in System Settings.
struct PaneIcon: View {
    let pane: SettingsPane

    var body: some View {
        Image(systemName: pane.symbol)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(pane.tint.gradient, in: .rect(cornerRadius: 6, style: .continuous))
    }
}

struct GeneralSettings: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        @Bindable var browser = browser
        Form {
            Section { DefaultBrowserRow() }
            Section {
                Toggle(isOn: $browser.settings.holdToQuit) {
                    Text("Hold ⌘Q to quit")
                    Text("Or press it twice. One press on its own only shows a reminder, so Hop doesn’t close by accident.")
                }
                Toggle(isOn: $browser.settings.littleHop) {
                    Text("Open links from other apps in Little Hop")
                    Text("A small window of their own. ⌘O moves the page into the main window.")
                }
            }
            UpdatesSettings()
        }
        .formStyle(.grouped)
    }
}

/// Whether Hop is the default browser, and the button to make it so.
struct DefaultBrowserRow: View {
    private let defaults = DefaultBrowser.shared

    var body: some View {
        HStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 52, height: 52)
            VStack(alignment: .leading, spacing: 3) {
                Text(defaults.isDefault ? "Hop is your default browser" : "Hop isn’t your default browser")
                    .font(.system(size: 13.5, weight: .semibold))
                Text(defaults.isDefault
                     ? "Links you open in other apps, and web pages saved on your Mac, open in Hop."
                     : "Links you open in other apps go to \(defaults.current ?? "another browser").")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if defaults.isDefault {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(.green)
                    .accessibilityLabel("Default browser")
            } else {
                Button("Make Default") { defaults.makeDefault() }
                    .buttonStyle(.borderedProminent)
                    .testLabel("make-default")
            }
        }
        .padding(.vertical, 6)
        .onAppear { defaults.refresh() }
    }
}

struct BrowsingSettings: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        @Bindable var browser = browser
        let engine = browser.settings.searchEngine
        Form {
            Section("Search") {
                Picker("Search engine", selection: $browser.settings.searchEngine) {
                    ForEach(SearchEngine.allCases) { Text($0.name).tag($0) }
                }
                Toggle(isOn: $browser.settings.completeAddresses) {
                    Text("Complete addresses as you type")
                    Text("Typing “g” fills in a site you visit often, like google.com. Keep typing to replace it, or press Return to go there.")
                }
                Toggle(isOn: $browser.settings.searchSuggestions) {
                    Text("Search suggestions")
                    Text(engine.suggestionURL(for: "a") == nil
                         ? "\(engine.name) doesn’t offer them."
                         : "What you type in the command bar is sent to \(engine.name) as you type, without cookies.")
                }
            }
            Section("Websites") {
                Picker(selection: $browser.settings.defaultZoom) {
                    ForEach(AppSettings.zoomLevels, id: \.self) { Text("\(Int(($0 * 100).rounded()))%").tag($0) }
                } label: {
                    Text("Page zoom")
                    Text("For every site, unless you zoom one yourself. Smaller fits more of a page beside the sidebar.")
                }
                Toggle(isOn: $browser.settings.blockAds) {
                    Text("Block ads and trackers")
                    Text(Blocker.shared.trouble.map { "Not blocking: \($0)" }
                         ?? "A short list built into Hop; nothing is downloaded. Turn it off for one site from the lock in the address bar.")
                }
                Toggle(isOn: $browser.settings.pdfViewer) {
                    Text("Open PDFs in Hop’s viewer")
                    Text("Page numbers, thumbnails, contents and fit to width. Off, PDFs open in Safari’s viewer.")
                }
                Toggle(isOn: $browser.settings.jsonViewer) {
                    Text("Open JSON in Hop’s viewer")
                    Text("A tree you can fold, search and copy paths from, for files of any size. Off, JSON shows as text.")
                }
                Picker("Auto-Play", selection: $browser.settings.autoplay) {
                    ForEach(AutoplayPolicy.allCases) { Text($0.label).tag($0) }
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct TabsSettings: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        @Bindable var browser = browser
        Form {
            Section {
                Picker("Archive unpinned tabs after", selection: $browser.settings.archiveAfter) {
                    ForEach(ArchiveAfter.allCases) { Text($0.label).tag($0) }
                }
                Picker("Put background tabs to sleep after", selection: $browser.settings.sleepAfter) {
                    ForEach(SleepAfter.allCases) { Text($0.label).tag($0) }
                }
            } footer: {
                Text("Archived tabs are kept in the Library (\(Shortcuts.shared.glyphs(for: .library))). A sleeping tab frees its memory and loads again when you go back to it.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle(isOn: $browser.settings.floatVideos) {
                    Text("Float videos when you switch tabs")
                    Text("A video playing with sound moves to picture in picture as you leave its tab. Double-click it to go back to the tab."
                         + (Shortcuts.shared.glyphs(for: .floatVideo).isEmpty ? "" : " \(Shortcuts.shared.glyphs(for: .floatVideo)) floats one by hand."))
                }
                Toggle(isOn: $browser.settings.peekFromPins) {
                    Text("Open pinned tabs’ links to other sites in Peek")
                    Text("The pinned tab stays on its page. ⇧-click any link to peek at it.")
                }
            }
            Section("Media") {
                Toggle(isOn: $browser.settings.showsMiniPlayer) {
                    Text("Show audio player for background tabs")
                    Text("A compact control bar at the bottom of the sidebar while a tab plays sound off-screen.")
                }
                Toggle(isOn: $browser.settings.keepsMediaKeys) {
                    Text("Keep AirPods and media keys on a paused tab")
                    Text("Off, Hop hands media keys back to other apps once Hop moves to the background.")
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct ProfilesSettings: View {
    @Environment(Browser.self) private var browser
    @State private var deleting: Profile?

    var body: some View {
        Form {
            Section {
                ForEach(browser.profiles) { profile in
                    ProfileRow(profile: profile) { deleting = profile }
                }
            } footer: {
                Text("Each profile keeps its own cookies, sign-ins and history. Pick a space’s profile by editing the space.")
                    .foregroundStyle(.secondary)
            }
            Button("Add Profile") { browser.createProfile(named: "") }
        }
        .formStyle(.grouped)
        .confirmationDialog("Delete “\(deleting?.name ?? "")”?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Delete Profile and Its Data", role: .destructive) {
                if let deleting { browser.delete(deleting) }
            }
        } message: {
            Text("Its cookies, sign-ins and history are removed from this Mac. Its spaces move to another profile.")
        }
    }
}

struct ProfileRow: View {
    @Environment(Browser.self) private var browser
    let profile: Profile
    let onDelete: () -> Void
    @State private var name = ""

    var body: some View {
        let spaces = browser.spaces.filter { $0.profileID == profile.id }.map(\.name)
        HStack {
            TextField("Name", text: $name)
                .textFieldStyle(.plain)
                .onSubmit { browser.rename(profile, to: name) }
            Text(spaces.isEmpty ? "No spaces" : spaces.joined(separator: ", "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Button(role: .destructive, action: onDelete) { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .disabled(browser.profiles.count < 2)
        }
        .onAppear { name = profile.name }
    }
}

/// Settings › General › Updates.
struct UpdatesSettings: View {
    private let updates = Updates.shared

    var body: some View {
        Section("Updates") {
            if updates.isOn {
                Toggle(isOn: Binding(get: { updates.checksAutomatically }, set: { updates.setChecksAutomatically($0) })) {
                    Text("Check for updates automatically")
                    Text("Hop looks at amr.sh once an hour. Nothing about you or your browsing is sent.")
                }
                Toggle(isOn: Binding(get: { updates.installsAutomatically }, set: { updates.setInstallsAutomatically($0) })) {
                    Text("Install updates when Hop quits")
                    Text("Otherwise Hop shows each new version and asks first.")
                }
                .disabled(!updates.checksAutomatically)
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Hop \(Updates.version) (\(Updates.build))")
                        // "Checked 5 minutes ago" keeps up while Settings is open.
                        TimelineView(.everyMinute) { context in
                            Text(updates.statusLine(now: context.date)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if updates.waiting != nil {
                        Button("Restart to Update…") { updates.restartToUpdate() }
                    } else {
                        Button("Check Now") { updates.check() }
                            .disabled(!updates.canCheck)
                    }
                }
            } else {
                LabeledContent("Hop \(Updates.version) (\(Updates.build))") {
                    Text("This build doesn’t update itself (\(Updates.commit))")
                        .foregroundStyle(.secondary)
                }
            }
        }
        // Sparkle's own update window can change a setting while this was closed.
        .onAppear { updates.refresh() }
    }
}
