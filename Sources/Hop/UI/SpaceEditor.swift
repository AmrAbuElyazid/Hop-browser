import SwiftUI

/// Creates a space, or edits one: its name, color and profile.
struct SpaceEditor: View {
    @Environment(Browser.self) private var browser
    @Environment(\.dismiss) private var dismiss
    let space: Space?

    @State private var name = ""
    @State private var tint = SpaceTint.blue
    @State private var profileID: UUID?
    @State private var newProfileName = ""
    /// Stands for "New Profile…" in the picker.
    private static let newProfile = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HopLandscape(tint: tint.color)
                .frame(height: 80)
                .overlay(alignment: .leading) {
                    Text(space == nil ? "New Space" : "Edit Space")
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                        .padding(.leading, 16)
                }
                .clipShape(.rect(cornerRadius: 14))
            TextField("Name", text: $name, prompt: Text(namePrompt))
                .textFieldStyle(.roundedBorder)
            HStack(spacing: 10) {
                ForEach(SpaceTint.allCases) { option in
                    Button { tint = option } label: {
                        Circle()
                            .fill(option.color.gradient)
                            .frame(width: 24, height: 24)
                            .overlay {
                                if option == tint {
                                    Image(systemName: "checkmark").font(.system(size: 12, weight: .bold))
                                        .foregroundStyle(.white).shadow(radius: 1)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(option.name)
                    .accessibilityAddTraits(option == tint ? .isSelected : [])
                    .help(option.name)
                }
            }
            .padding(.vertical, 4)
            Picker("Profile", selection: $profileID) {
                ForEach(browser.profiles) { profile in
                    Text(profile.name).tag(Optional(profile.id))
                }
                Divider()
                Text("New Profile…").tag(Optional(Self.newProfile))
            }
            .testLabel("space-profile")
            if profileID == Self.newProfile {
                TextField("New profile name", text: $newProfileName)
                    .textFieldStyle(.roundedBorder)
            }
            Text("Spaces with the same profile share sign-ins, cookies and history.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                if let space, browser.spaces.count > 1 {
                    Button("Delete Space", role: .destructive) {
                        browser.confirmDelete(space) { dismiss() }
                    }
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(space == nil ? "Create" : "Save") {
                    save()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 400)
        .onAppear {
            name = space?.name ?? ""
            tint = space?.tint ?? nextFreeTint
            profileID = space?.profileID ?? browser.currentSpace.profileID
        }
    }

    /// For a new space, the name it gets if you don't type one.
    private var namePrompt: String {
        guard space == nil else { return "Name" }
        if profileID == Self.newProfile { return browser.uniqueSpaceName(browser.newProfileName(newProfileName)) }
        return browser.unnamedSpaceName(profileID: profileID ?? browser.currentSpace.profileID)
    }

    private var nextFreeTint: SpaceTint {
        let used = Set(browser.spaces.map(\.tint))
        return SpaceTint.allCases.first { !used.contains($0) } ?? .blue
    }

    private func save() {
        var chosen = profileID ?? browser.currentSpace.profileID
        if chosen == Self.newProfile { chosen = browser.createProfile(named: newProfileName).id }
        if let space {
            browser.update(space, name: name, tint: tint, profileID: chosen)
        } else {
            browser.createSpace(name: name, tint: tint, profileID: chosen)
        }
    }
}
