import SwiftUI

/// Moving over from Dia or Arc: their spaces, pinned tabs, favorites,
/// history, archived tabs, passwords and sign-ins. Everything is read on
/// this Mac; nothing is sent anywhere, and they're left as they were.
struct ImportSheet: View {
    @Environment(Browser.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @State private var source: ImportSource = ImportSource.allCases.first(where: \.isInstalled) ?? .dia
    @State private var takeSidebar = true
    @State private var takeHistory = true
    @State private var takeArchive = true
    @State private var takePasswords = true
    @State private var takeCookies = true
    @State private var working = false
    @State private var job: Task<Void, Never>?
    /// The Hop profile the source's main profile goes into, when there's a choice.
    @State private var destination: UUID?
    @State private var result: ImportResult?
    @State private var preview: Preview?

    /// What's there to bring in, counted when the source is chosen.
    nonisolated struct Preview: Equatable, Sendable {
        var source: ImportSource
        var spaces = 0, pinned = 0, favorites = 0, archived = 0, profiles = 0, passwords = 0, cookies = 0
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

                if browser.profiles.count > 1 {
                    // Its sign-ins and history go with it: asked, not guessed.
                    Picker("Into profile", selection: $destination) {
                        ForEach(browser.profiles) { Text($0.name).tag(Optional($0.id)) }
                    }
                    .disabled(working || result != nil)
                    Text("\(source.rawValue)’s main profile, with its sign-ins and history, goes into this one. Its other profiles go into Hop profiles of the same name.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                let counts = preview?.source == source ? preview : nil
                Toggle(isOn: $takeSidebar) {
                    Text("Spaces, pinned tabs and favorites")
                    Text(counts.map { sidebarCaption($0) } ?? "Reading…")
                }
                // Dia's pinned tabs aren't counted until Dia is asked, so Dia's stays on offer.
                .disabled(source == .arc && counts?.spaces == 0 && counts?.favorites == 0)
                Toggle(isOn: $takeHistory) {
                    Text("History")
                    Text("Helps the address bar complete sites you visit. Each \(source.rawValue) profile’s history goes to the matching Hop profile.")
                }
                Toggle(isOn: $takeArchive) {
                    Text("Archived tabs")
                    Text(counts.map { "The latest \($0.archived), findable from the command bar." } ?? "Reading…")
                }
                .disabled(counts?.archived == 0)
                Toggle(isOn: $takePasswords) {
                    Text("Passwords")
                    Text(counts.map { "\($0.passwords) saved. macOS will ask you to let Hop read \(source.rawValue)’s password key; they go into your Keychain for Hop." } ?? "Reading…")
                }
                .disabled(counts?.passwords == 0)
                Toggle(isOn: $takeCookies) {
                    Text("Sign-ins")
                    Text(counts.map { "\($0.cookies) cookies, so sites you’re signed in to in \(source.rawValue) are signed in here too. They use the same key as passwords; macOS asks once." } ?? "Reading…")
                }
                .disabled(counts?.cookies == 0)
                Text("Open tabs stay in \(source.rawValue). A few sites keep you signed in by other means than cookies and may ask again.")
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
                    Button("Cancel") {
                        // Stops before anything is brought in; what macOS is asking still finishes.
                        job?.cancel()
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    Button(working ? "Bringing It Over…" : "Move Over") { run() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(installed.isEmpty || working || !(takeSidebar || takeHistory || takeArchive || takePasswords || takeCookies))
                } else {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 460)
        .task(id: source) {
            destination = browser.destination(for: source)
            // Off the main thread: it reads big files (Arc's sidebar, other
            // browsers' saved sign-ins and cookies).
            let source = source
            let counted = await Task.detached(priority: .userInitiated) { Self.count(source) }.value
            if counted.source == self.source { preview = counted }
        }
    }

    private func sidebarCaption(_ counts: Preview) -> String {
        switch source {
        case .arc:
            "\(counts.spaces) spaces with \(counts.pinned) pinned tabs, and \(counts.favorites) favorites, which each of their profile’s spaces gets."
        case .dia:
            "\(counts.spaces) spaces with \(counts.pinned) links in folders. Each space’s pinned tabs become its favorites: Hop asks Dia for them, opening it hidden if needed, and macOS asks you to allow that."
        }
    }

    nonisolated static func count(_ source: ImportSource) -> Preview {
        let sidebar = source.sidebar()
        return Preview(source: source, spaces: sidebar?.spaces.count ?? 0, pinned: sidebar?.pinnedCount ?? 0,
                       favorites: sidebar?.favoritesCount ?? 0, archived: Import.archive(from: source).count,
                       profiles: source.profiles.count, passwords: ImportPasswords.count(in: source),
                       cookies: ImportCookies.count(in: source))
    }

    private func run() {
        working = true
        let source = source, sidebar = takeSidebar, history = takeHistory, archive = takeArchive
        let passwords = takePasswords, cookies = takeCookies
        let into = browser.profiles.count > 1 ? destination : nil
        job = Task {
            let bundle = await ImportBundle.read(source, sidebar: sidebar, history: history, archive: archive,
                                                 passwords: passwords, cookies: cookies)
            guard !Task.isCancelled else { return }
            var done = browser.migrate(bundle, into: into)
            // Done once the sign-ins are in WebKit, so the first page you open has them.
            done.cookies = await browser.cookieImport?.value ?? 0
            result = done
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
        if result.cookies > 0 { parts.append("\(result.cookies) sign-in cookies") }
        if result.cookiesMissed > 0 { parts.append("(\(result.cookiesMissed) cookies couldn’t be read)") }
        var text = parts.isEmpty ? "Nothing new to bring over." : "Brought over " + parts.joined(separator: ", ") + "."
        switch result.pinnedMissed {
        case .notAllowed?:
            text += " Dia’s pinned tabs need your OK: allow Hop under System Settings › Privacy & Security › Automation, then move over again."
        case .unavailable?:
            text += " Dia didn’t answer, so its pinned tabs didn’t come: open a Dia window and move over again."
        default: break
        }
        return text
    }
}
