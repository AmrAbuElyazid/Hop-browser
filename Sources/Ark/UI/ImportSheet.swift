import SwiftUI

/// Moving over from Dia or Arc: their spaces, pinned tabs, favorites,
/// history and archived tabs. Everything is read from their files on this
/// Mac; nothing is sent anywhere, and they're left as they were.
struct ImportSheet: View {
    @Environment(Browser.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @State private var source: ImportSource = ImportSource.allCases.first(where: \.isInstalled) ?? .dia
    @State private var takeSidebar = true
    @State private var takeHistory = true
    @State private var takeArchive = true
    @State private var takePasswords = true
    @State private var working = false
    @State private var result: ImportResult?
    @State private var preview: Preview?

    /// What's there to bring in, counted when the source is chosen.
    struct Preview: Equatable {
        var source: ImportSource
        var spaces = 0, pinned = 0, favorites = 0, archived = 0, profiles = 0, passwords = 0
    }

    var body: some View {
        let installed = ImportSource.allCases.filter(\.isInstalled)
        VStack(alignment: .leading, spacing: 14) {
            Text("Move Over from Another Browser").font(.title3.weight(.semibold))
            if installed.isEmpty {
                Text("Neither Dia nor Arc is on this Mac.").foregroundStyle(.secondary)
            } else {
                Picker("From", selection: $source) {
                    ForEach(installed) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .disabled(working || result != nil)

                let counts = preview?.source == source ? preview : nil
                Toggle(isOn: $takeSidebar) {
                    Text("Spaces, pinned tabs and favorites")
                    Text(counts.map { sidebarCaption($0) } ?? "Reading…")
                }
                .disabled(counts?.spaces == 0 && counts?.favorites == 0)
                Toggle(isOn: $takeHistory) {
                    Text("History")
                    Text("Helps the address bar complete sites you visit. Each \(source.rawValue) profile’s history goes to the matching Ark profile.")
                }
                Toggle(isOn: $takeArchive) {
                    Text("Archived tabs")
                    Text(counts.map { "The latest \($0.archived), findable from the command bar." } ?? "Reading…")
                }
                .disabled(counts?.archived == 0)
                Toggle(isOn: $takePasswords) {
                    Text("Passwords")
                    Text(counts.map { "\($0.passwords) saved. macOS will ask you to let Ark read \(source.rawValue)’s password key; they go into your Keychain for Ark." } ?? "Reading…")
                }
                .disabled(counts?.passwords == 0)
                Text("Open tabs and sign-ins stay in \(source.rawValue): sites will ask you to sign in again in Ark.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let result {
                let complete = result.pinnedMissed == nil
                Label(summary(result), systemImage: complete ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(complete ? .green : .orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                if result == nil {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(working ? "Bringing It Over…" : "Move Over") { run() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(installed.isEmpty || working || !(takeSidebar || takeHistory || takeArchive || takePasswords))
                } else {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 460)
        .task(id: source) { preview = Self.count(source) }
    }

    private func sidebarCaption(_ counts: Preview) -> String {
        switch source {
        case .arc:
            "\(counts.spaces) spaces with \(counts.pinned) pinned tabs, and \(counts.favorites) favorites, which each of their profile’s spaces gets."
        case .dia:
            "\(counts.spaces) spaces with \(counts.pinned) links in folders. Each space’s pinned tabs become its favorites: Ark asks Dia for them, opening it hidden if needed, and macOS asks you to allow that."
        }
    }

    static func count(_ source: ImportSource) -> Preview {
        let sidebar = source.sidebar()
        return Preview(source: source, spaces: sidebar?.spaces.count ?? 0, pinned: sidebar?.pinnedCount ?? 0,
                       favorites: sidebar?.favoritesCount ?? 0, archived: Import.archive(from: source).count,
                       profiles: source.profiles.count, passwords: ImportPasswords.count(in: source))
    }

    private func run() {
        working = true
        let source = source, sidebar = takeSidebar, history = takeHistory, archive = takeArchive, passwords = takePasswords
        Task {
            let bundle = await ImportBundle.read(source, sidebar: sidebar, history: history, archive: archive, passwords: passwords)
            result = browser.migrate(bundle)
            working = false
        }
    }

    private func summary(_ result: ImportResult) -> String {
        var parts: [String] = []
        if result.spaces > 0 { parts.append("\(result.spaces) spaces") }
        if result.tabs > 0 { parts.append("\(result.tabs) pinned tabs") }
        if result.favorites > 0 { parts.append("\(result.favorites) favorites") }
        if result.history > 0 { parts.append("\(result.history) pages of history") }
        if result.archived > 0 { parts.append("\(result.archived) archived tabs") }
        if result.passwords > 0 { parts.append("\(result.passwords) passwords") }
        if result.passwordsMissed > 0 { parts.append("(\(result.passwordsMissed) passwords couldn’t be read)") }
        var text = parts.isEmpty ? "Nothing new to bring over." : "Brought over " + parts.joined(separator: ", ") + "."
        switch result.pinnedMissed {
        case .notAllowed?:
            text += " Dia’s pinned tabs need your OK: allow Ark under System Settings › Privacy & Security › Automation, then move over again."
        case .unavailable?:
            text += " Dia didn’t answer, so its pinned tabs didn’t come: open a Dia window and move over again."
        default: break
        }
        return text
    }
}
