import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            SwiftUI.Tab("General", systemImage: "gearshape") { GeneralSettings() }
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
            Picker("Archive unpinned tabs after", selection: $browser.settings.archiveAfter) {
                ForEach(ArchiveAfter.allCases) { Text($0.label).tag($0) }
            }
            Picker("Put background tabs to sleep after", selection: $browser.settings.sleepAfter) {
                ForEach(SleepAfter.allCases) { Text($0.label).tag($0) }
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
