import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            SwiftUI.Tab("General", systemImage: "gearshape") { GeneralSettings() }
            SwiftUI.Tab("Passwords", systemImage: "key") { PasswordsSettings() }
            SwiftUI.Tab("Profiles", systemImage: "person.2") { ProfilesSettings() }
        }
        .frame(width: 500)
    }
}

struct GeneralSettings: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        @Bindable var browser = browser
        Form {
            Picker("Search engine", selection: $browser.settings.searchEngine) {
                ForEach(SearchEngine.allCases) { Text($0.name).tag($0) }
            }
            Toggle(isOn: $browser.settings.completeAddresses) {
                Text("Complete addresses as you type")
                Text("Typing “g” fills in a site you visit often, like google.com, with the added part selected: keep typing to replace it, or press Return to go there.")
            }
            Toggle(isOn: $browser.settings.searchSuggestions) {
                Text("Search suggestions")
                Text(browser.settings.searchEngine.suggestionURL(for: "a") == nil
                     ? "\(browser.settings.searchEngine.name) doesn’t offer them."
                     : "What you type in the command bar is sent to \(browser.settings.searchEngine.name) as you type, without cookies.")
            }
            Toggle(isOn: $browser.settings.blockAds) {
                Text("Block ads and trackers")
                Text(Blocker.shared.trouble.map { "Not blocking: \($0)" }
                     ?? "A short list of ad and tracking networks, built in; nothing is downloaded. Turn it off for one site from the lock in the address bar.")
            }
            Toggle(isOn: $browser.settings.floatVideos) {
                Text("Float videos when you switch tabs")
                Text("A video playing with sound moves to picture in picture as you leave its tab, and back when you return; double-click the floating video to go back to it. ⇧⌘P floats one by hand.")
            }
            Toggle(isOn: $browser.settings.littleHop) {
                Text("Open links from other apps in Little Hop")
                Text("A small window of their own; “Open in Hop” moves one into the main window.")
            }
            Toggle(isOn: $browser.settings.peekFromPins) {
                Text("Open pinned tabs’ links to other sites in Peek")
                Text("The pinned tab stays on its page. ⇧-click any link to peek at it.")
            }
            Toggle(isOn: $browser.settings.pdfViewer) {
                Text("Open PDFs in Hop’s viewer")
                Text("Shows a persistent bar with page numbers, thumbnails, table of contents and fit to width. Turn off to use Safari’s PDF viewer.")
            }
            Picker("Archive unpinned tabs after", selection: $browser.settings.archiveAfter) {
                ForEach(ArchiveAfter.allCases) { Text($0.label).tag($0) }
            }
            Picker("Put background tabs to sleep after", selection: $browser.settings.sleepAfter) {
                ForEach(SleepAfter.allCases) { Text($0.label).tag($0) }
            }
            UpdatesSettings()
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
