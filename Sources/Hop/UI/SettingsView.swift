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
}

/// Which pane Settings shows; kept while Hop runs, so it opens where it was.
@Observable
final class SettingsNavigation {
    static let shared = SettingsNavigation()
    var pane: SettingsPane = .general
    /// The search result picked, its row tinted until the search is cleared.
    private(set) var found: SettingsItem?
    var search = "" {
        didSet { if search != oldValue { found = nil } }
    }

    func open(_ item: SettingsItem) {
        pane = item.pane
        found = item
    }

    /// Edit › Find while Settings is in front: its search field takes the typing.
    private(set) var findRequests = 0
    func find() { findRequests += 1 }
}

struct SettingsView: View {
    @Bindable private var navigation = SettingsNavigation.shared
    @FocusState private var searching: Bool
    @FocusState private var panesFocused: Bool
    @State private var hoveredPane: SettingsPane?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 0) {
                if navigation.search.trimmingCharacters(in: .whitespaces).isEmpty {
                    panes
                } else {
                    results
                }
                Spacer(minLength: 0)
                HopSignature()
                    .padding(.horizontal, 22)
                    .padding(.bottom, 28)
            }
            .frame(minWidth: 210, maxHeight: .infinity, alignment: .top)
            .background {
                LinearGradient(colors: [Color.indigo.opacity(0.05), Color.indigo.opacity(dark ? 0.23 : 0.11)],
                               startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()
            }
            .navigationSplitViewColumnWidth(214)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            VStack(alignment: .leading, spacing: 0) {
                Text(navigation.pane.title)
                    .font(.system(size: 29, weight: .bold, design: .rounded))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 36)
                    .padding(.top, 12)
                    .padding(.bottom, 10)
                ScrollViewReader { scroll in
                    pane
                        .task(id: navigation.found) {
                            if let found = navigation.found { scroll.scrollTo(found, anchor: .center) }
                        }
                }
            }
            .background((dark ? Color(red: 0.12, green: 0.12, blue: 0.14) : Color(white: 0.99)).ignoresSafeArea())
            .navigationTitle("Hop Settings")
            .toolbar(removing: .title)
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        }
        .tint(.indigo)
        // Return opens the first result. It has to come before searchable to run.
        .onSubmit(of: .search) {
            if let first = SettingsItem.matching(navigation.search).first { navigation.open(first) }
        }
        .searchable(text: $navigation.search, placement: .sidebar, prompt: "Search settings")
        .searchFocused($searching)
        .focusedSceneValue(\.settingsNavigation, navigation)
        .onChange(of: navigation.findRequests) { searching = true }
        .frame(width: 840, height: 620)
        .onDisappear { navigation.search = "" }
    }

    private var panes: some View {
        let choices = SettingsPane.allCases
        return VStack(spacing: 3) {
            ForEach(choices) { pane in
                let selected = navigation.pane == pane
                Button {
                    navigation.pane = pane
                    panesFocused = true
                } label: {
                    Text(pane.title)
                        .font(.system(size: 14, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? .primary : .secondary)
                        .padding(.horizontal, 14)
                        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                        .background(RowBackground(selected: selected, hovering: hoveredPane == pane))
                        .background(.indigo.opacity(selected && panesFocused ? 0.15 : 0), in: .rect(cornerRadius: 8))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside { hoveredPane = pane }
                    else if hoveredPane == pane { hoveredPane = nil }
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
                .testLabel("pane-\(pane.rawValue)")
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 14)
        .focusable()
        .focused($panesFocused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.upArrow, .downArrow]) { key in
            guard let index = choices.firstIndex(of: navigation.pane) else { return .ignored }
            let next = index + (key.key == .upArrow ? -1 : 1)
            if choices.indices.contains(next) { navigation.pane = choices[next] }
            return .handled
        }
    }

    @ViewBuilder private var results: some View {
        let items = SettingsItem.matching(navigation.search)
        List(items, selection: Binding<SettingsItem?>(
            get: { navigation.found }, set: { if let item = $0 { navigation.open(item) } })) { item in
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).lineLimit(3)
                Text(item.pane.title).font(.caption).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
            .accessibilityLabel("\(item.title), \(item.pane.title)")
            .testLabel("setting-\(item)")
        }
        .scrollContentBackground(.hidden)
        .overlay {
            if items.isEmpty { Text("No results").foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder private var pane: some View {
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
}

/// The round full stop on Hop's wordmark follows the start page's bounce.
private struct HopSignature: View {
    var body: some View {
        HStack(alignment: .bottom, spacing: 3) {
            Text("Hop")
                .font(.system(size: 32, weight: .heavy, design: .rounded))
                .tracking(-1.4)
            Canvas { context, size in
                let w = size.width, h = size.height
                let trail = Path { p in
                    p.move(to: CGPoint(x: 0, y: h * 0.76))
                    p.addQuadCurve(to: CGPoint(x: 0.26 * w, y: h * 0.80), control: CGPoint(x: 0.13 * w, y: h * 0.12))
                    p.addQuadCurve(to: CGPoint(x: 0.72 * w, y: h * 0.80), control: CGPoint(x: 0.48 * w, y: -h * 0.57))
                    p.addQuadCurve(to: CGPoint(x: w - 8, y: h * 0.40), control: CGPoint(x: 0.79 * w, y: h * 0.40))
                }
                context.stroke(trail, with: .color(.primary.opacity(0.45)),
                               style: StrokeStyle(lineWidth: 1.6, lineCap: .round, dash: [0.3, 4]))
                let ball = CGRect(x: w - 15, y: h * 0.40 - 7.5, width: 15, height: 15)
                context.fill(Path(ellipseIn: ball), with: .radialGradient(
                    Gradient(colors: [Color(white: 0.96), .cyan, .indigo]),
                    center: CGPoint(x: ball.midX - 3, y: ball.midY - 4), startRadius: 0, endRadius: 12))
            }
            .frame(height: 38)
            .accessibilityHidden(true)
        }
    }
}

struct GeneralSettings: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        @Bindable var browser = browser
        SettingsForm {
            Section { DefaultBrowserRow().settingsItem(.defaultBrowser) }
            Section("Opening and quitting") {
                Toggle(isOn: $browser.settings.holdToQuit) {
                    Text(SettingsItem.holdToQuit.title)
                    Text("A single press shows a reminder. Press twice to quit immediately.")
                }
                .settingsItem(.holdToQuit)
                Toggle(isOn: $browser.settings.littleHop) {
                    Text(SettingsItem.littleHop.title)
                    Text("Press ⌘O to move the page into the main window.")
                }
                .settingsItem(.littleHop)
            }
            Section("Downloads") { DownloadLocationRow().settingsItem(.downloadLocation) }
            UpdatesSettings()
        }
    }
}

/// Where downloads go, as in Safari: Downloads, the folder picked last, or a
/// save panel for each download. Other… picks the folder.
struct DownloadLocationRow: View {
    @Environment(Browser.self) private var browser
    /// Puts the menu back on what's chosen after Other…, whatever the panel did.
    @State private var resets = 0

    private enum Choice: Hashable { case downloads, folder, ask, other }

    var body: some View {
        let settings = browser.settings
        Picker(selection: Binding(get: { Self.choice(settings) }, set: pick)) {
            Text("Downloads").tag(Choice.downloads)
            if let path = settings.downloadFolder { Text(FileManager.default.displayName(atPath: path)).tag(Choice.folder) }
            Text("Ask for each download").tag(Choice.ask)
            Divider()
            Text("Other…").tag(Choice.other)
        } label: {
            Text(SettingsItem.downloadLocation.title)
            if let detail = Self.detail(settings) { Text(detail) }
        }
        .id(resets)
        .testLabel("download-location")
    }

    private static func choice(_ settings: AppSettings) -> Choice {
        switch settings.downloadLocation {
        case .downloads: .downloads
        case .folder: settings.downloadFolder == nil ? .downloads : .folder
        case .ask: .ask
        }
    }

    private static func detail(_ settings: AppSettings) -> String? {
        switch settings.downloadLocation {
        case .downloads: return nil
        case .ask: return "Choose the folder and name as each download starts. Cancel stops it."
        case .folder:
            guard let path = settings.downloadFolder else { return nil }
            return DownloadManager.canSave(in: URL(fileURLWithPath: path, isDirectory: true))
                ? (path as NSString).abbreviatingWithTildeInPath
                : "“\(FileManager.default.displayName(atPath: path))” isn’t available, so files go to Downloads."
        }
    }

    private func pick(_ choice: Choice) {
        switch choice {
        case .downloads: browser.settings.downloadLocation = .downloads
        case .folder: browser.settings.downloadLocation = .folder
        case .ask: browser.settings.downloadLocation = .ask
        case .other: chooseFolder()
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Select"
        panel.message = "Choose where Hop saves downloads."
        panel.directoryURL = browser.downloads.folder
        let window = NSApp.keyWindow
        Task {
            let response = if let window { await panel.beginSheetModal(for: window) } else { await panel.begin() }
            if response == .OK, let url = panel.url {
                var settings = browser.settings
                // Downloads itself is already in the menu.
                if url.resolvingSymlinksInPath().path == Store.downloads.resolvingSymlinksInPath().path {
                    settings.downloadLocation = .downloads
                } else {
                    settings.downloadFolder = url.path
                    settings.downloadLocation = .folder
                }
                browser.settings = settings
            }
            resets += 1
        }
    }
}

/// Whether Hop is the default browser, and the button to make it so.
struct DefaultBrowserRow: View {
    private let defaults = DefaultBrowser.shared

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Default browser")
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                Text(defaults.isDefault
                     ? "Hop opens links from other apps and web pages saved on this Mac."
                     : "Links from other apps open in \(defaults.current ?? "another browser").")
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
        SettingsForm {
            Section("Search") {
                Picker(SettingsItem.searchEngine.title, selection: $browser.settings.searchEngine) {
                    ForEach(SearchEngine.allCases) { Text($0.name).tag($0) }
                }
                .settingsItem(.searchEngine)
                Toggle(isOn: $browser.settings.completeAddresses) {
                    Text(SettingsItem.completeAddresses.title)
                    Text("Press Return to accept an address from your history, or keep typing.")
                }
                .settingsItem(.completeAddresses)
                Toggle(isOn: $browser.settings.searchSuggestions) {
                    Text(SettingsItem.searchSuggestions.title)
                    Text(engine.suggestionURL(for: "a") == nil
                         ? "\(engine.name) doesn’t offer them."
                         : "What you type in the command bar is sent to \(engine.name) as you type, without cookies.")
                }
                .settingsItem(.searchSuggestions)
            }
            Section("Websites") {
                Picker(selection: $browser.settings.defaultZoom) {
                    ForEach(AppSettings.zoomLevels, id: \.self) { Text("\(Int(($0 * 100).rounded()))%").tag($0) }
                } label: {
                    Text(SettingsItem.defaultZoom.title)
                    Text("Sites with their own zoom level keep it.")
                }
                .settingsItem(.defaultZoom)
                Toggle(isOn: $browser.settings.copyOnSelect) {
                    Text(SettingsItem.copyOnSelect.title)
                    Text("Selecting with the mouse replaces what’s on the clipboard. Text fields are left alone.")
                }
                .settingsItem(.copyOnSelect)
                Toggle(isOn: $browser.settings.blockAds) {
                    Text(SettingsItem.blockAds.title)
                    Text(Blocker.shared.trouble.map { "Not blocking: \($0)" }
                         ?? "Hop uses a built-in list. Click the lock in the address bar to allow ads on one site.")
                }
                .settingsItem(.blockAds)
                Picker(SettingsItem.autoplay.title, selection: $browser.settings.autoplay) {
                    ForEach(AutoplayPolicy.allCases) { Text($0.label).tag($0) }
                }
                .settingsItem(.autoplay)
            }
            Section("File viewers") {
                Toggle(isOn: $browser.settings.pdfViewer) {
                    Text(SettingsItem.pdfViewer.title)
                    Text("View thumbnails, the table of contents and page controls.")
                }
                .settingsItem(.pdfViewer)
                Toggle(isOn: $browser.settings.jsonViewer) {
                    Text(SettingsItem.jsonViewer.title)
                    Text("Fold sections, search the file and copy paths.")
                }
                .settingsItem(.jsonViewer)
            }
        }
    }
}

struct TabsSettings: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        @Bindable var browser = browser
        SettingsForm {
            Section {
                Picker(SettingsItem.archiveAfter.title, selection: $browser.settings.archiveAfter) {
                    ForEach(ArchiveAfter.allCases) { Text($0.label).tag($0) }
                }
                .settingsItem(.archiveAfter)
                Picker(SettingsItem.sleepAfter.title, selection: $browser.settings.sleepAfter) {
                    ForEach(SleepAfter.allCases) { Text($0.label).tag($0) }
                }
                .settingsItem(.sleepAfter)
            } header: {
                Text("Tab cleanup")
            } footer: {
                Text("Find archived tabs in the Library. Sleeping tabs free up memory and reload when selected.")
                    .foregroundStyle(.secondary)
            }
            Section("While browsing") {
                Toggle(isOn: $browser.settings.floatVideos) {
                    Text(SettingsItem.floatVideos.title)
                    Text("Keep videos with sound in view. Double-click to return to the tab."
                         + (Shortcuts.shared.glyphs(for: .floatVideo).isEmpty ? "" : " Use \(Shortcuts.shared.glyphs(for: .floatVideo)) to float a video manually."))
                }
                .settingsItem(.floatVideos)
                Toggle(isOn: $browser.settings.peekFromPins) {
                    Text(SettingsItem.peekFromPins.title)
                    Text("Keep the pinned page in place. Shift-click any link to peek.")
                }
                .settingsItem(.peekFromPins)
            }
            Section("Media") {
                Toggle(isOn: $browser.settings.showsMiniPlayer) {
                    Text(SettingsItem.showsMiniPlayer.title)
                    Text("Control playback from the bottom of the sidebar.")
                }
                .settingsItem(.showsMiniPlayer)
                Toggle(isOn: $browser.settings.keepsMediaKeys) {
                    Text(SettingsItem.keepsMediaKeys.title)
                    Text("Turn off to let other apps take over when you leave Hop.")
                }
                .settingsItem(.keepsMediaKeys)
            }
        }
    }
}

struct ProfilesSettings: View {
    @Environment(Browser.self) private var browser
    @State private var deleting: Profile?

    var body: some View {
        SettingsForm {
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
    @FocusState private var editing: Bool

    var body: some View {
        let spaces = browser.spaces.filter { $0.profileID == profile.id }.map(\.name)
        HStack {
            TextField("Name", text: $name)
                .textFieldStyle(.plain)
                .focused($editing)
                .onSubmit { commit() }
                .onChange(of: editing) { if !editing { commit() } }
                .testLabel("profile:" + profile.name)
            Text(spaces.isEmpty ? "No spaces" : spaces.joined(separator: ", "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Button(role: .destructive, action: onDelete) { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .disabled(browser.profiles.count < 2)
                .accessibilityLabel("Delete \(profile.name)")
        }
        .onAppear { name = profile.name }
        // Another pane chosen, or Settings closed, while it's being typed.
        .onDisappear { commit() }
    }

    /// Saves the name being typed; an empty one goes back to what it was.
    private func commit() {
        guard name != profile.name else { return }
        browser.rename(profile, to: name)
        name = browser.profiles.first { $0.id == profile.id }?.name ?? name
    }
}

/// Settings › General › Updates.
struct UpdatesSettings: View {
    private let updates = Updates.shared

    var body: some View {
        Section(SettingsItem.updates.title) {
            if updates.isOn {
                Toggle(isOn: Binding(get: { updates.checksAutomatically }, set: { updates.setChecksAutomatically($0) })) {
                    Text("Check for updates automatically")
                    Text("Hop looks at GitHub once an hour. Nothing about you or your browsing is sent.")
                }
                .settingsItem(.updates)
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
                .settingsItem(.updates)
            }
        }
        // Sparkle's own update window can change a setting while this was closed.
        .onAppear { updates.refresh() }
    }
}
