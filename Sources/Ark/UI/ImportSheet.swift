import SwiftUI

/// Bringing in what you had in Arc or Dia. Everything is read from their
/// files on this Mac; nothing is sent anywhere, and they're left as they were.
struct ImportSheet: View {
    @Environment(Browser.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @State private var source: ImportSource = ImportSource.allCases.first(where: \.isInstalled) ?? .arc
    @State private var takeSidebar = true
    @State private var takeHistory = true
    @State private var working = false
    @State private var result: ImportResult?

    var body: some View {
        let installed = ImportSource.allCases.filter(\.isInstalled)
        let arc = source == .arc ? Import.arcSidebar() : nil
        VStack(alignment: .leading, spacing: 14) {
            Text("Import from Another Browser").font(.title3.weight(.semibold))
            if installed.isEmpty {
                Text("Neither Arc nor Dia is on this Mac.").foregroundStyle(.secondary)
            } else {
                Picker("From", selection: $source) {
                    ForEach(installed) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .disabled(working || result != nil)

                if source == .arc {
                    Toggle(isOn: $takeSidebar) {
                        Text("Spaces, pinned tabs and folders")
                        Text(arc.map { "\($0.spaces.count) spaces, \($0.pinnedCount) pinned tabs and \($0.favoritesCount) favorites. Each space comes in as a new space; favorites become a folder at the top." }
                             ?? "Arc’s sidebar file couldn’t be read.")
                    }
                    .disabled(arc == nil)
                } else {
                    Toggle(isOn: $takeSidebar) {
                        Text("Bookmarks bar")
                        Text("As a folder in the current space.")
                    }
                }
                Toggle(isOn: $takeHistory) {
                    Text("History")
                    Text("Helps the address bar complete sites you visit. Each \(source.rawValue) profile’s history goes to the Ark profile of the same name.")
                }
                Text("Passwords will come with Ark’s password manager.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let result {
                Label(summary(result), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
            HStack {
                Spacer()
                if result == nil {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(working ? "Importing…" : "Import") { run(arc: arc) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(installed.isEmpty || working || !(takeSidebar || takeHistory))
                } else {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func run(arc: ArcSidebar?) {
        working = true
        let source = source
        let wantsHistory = takeHistory
        let wantsSidebar = takeSidebar
        Task {
            // History files can be large; they're read off the main thread.
            let history = wantsHistory ? await Task.detached {
                Dictionary(uniqueKeysWithValues: source.profiles.map { ($0, Import.history(from: source, profile: $0)) })
            }.value : [:]
            switch source {
            case .arc:
                result = browser.importFromArc(sidebar: wantsSidebar ? arc : nil, history: history)
            case .dia:
                let bookmarks = wantsSidebar ? source.profiles.prefix(1).flatMap { Import.bookmarksBar(from: source, profile: $0) } : []
                result = browser.importFromDia(bookmarks: bookmarks, history: history)
            }
            working = false
        }
    }

    private func summary(_ result: ImportResult) -> String {
        var parts: [String] = []
        if result.spaces > 0 { parts.append("\(result.spaces) spaces") }
        if result.tabs > 0 { parts.append("\(result.tabs) pinned tabs") }
        if result.history > 0 { parts.append("\(result.history) pages of history") }
        return parts.isEmpty ? "Nothing new to bring in." : "Brought in " + parts.joined(separator: ", ") + "."
    }
}
