import SwiftUI

/// The Library (⌘Y): tabs that archived themselves, and history, by day.
struct LibraryView: View {
    @Environment(Browser.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @State private var page = Page.archive
    @State private var query = ""
    @State private var revision = 0
    @State private var confirmingClear = false
    @FocusState private var searching: Bool

    enum Page: String, CaseIterable, Identifiable {
        case archive = "Archived", history = "History"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("", selection: $page) {
                    ForEach(Page.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
                TextField("Search", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .focused($searching)
                if page == .history {
                    Button("Clear…") { confirmingClear = true }
                }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(14)
            Divider()
            List {
                switch page {
                case .archive: archiveRows
                case .history: historyRows
                }
            }
            .listStyle(.inset)
            .id(revision)
        }
        .frame(width: 640, height: 520)
        .onChange(of: browser.libraryFindRequests) { searching = true }
        .confirmationDialog("Clear history for this space’s profile?", isPresented: $confirmingClear) {
            Button("The Last Hour") { clear(since: Date.now.addingTimeInterval(-3600)) }
            Button("Today") { clear(since: Calendar.current.startOfDay(for: .now)) }
            Button("All History", role: .destructive) { clear(since: nil) }
        } message: {
            Text("Pages you visited in that time are forgotten. Open tabs and the archive stay.")
        }
    }

    // MARK: Archived tabs

    @ViewBuilder private var archiveRows: some View {
        let items = filtered(browser.archive, title: \.title, url: \.url)
        if items.isEmpty {
            Text(browser.archive.isEmpty ? "Tabs you don’t pin archive themselves after a while, and wait here."
                                         : "Nothing matches.").foregroundStyle(.secondary)
        }
        ForEach(groups(items, by: \.archivedAt), id: \.title) { group in
            Section(group.title) {
                ForEach(group.items) { item in
                    row(title: item.title, url: item.url,
                        detail: [browser.space(item.spaceID)?.name, item.archivedAt.formatted(date: .omitted, time: .shortened)]
                            .compactMap { $0 }.joined(separator: " · "))
                        .onTapGesture(count: 2) { reopen(item) }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { reopen(item) }
                        .contextMenu {
                            Button("Reopen") { reopen(item) }
                            Button("Copy Link") { copy(item.url) }
                            Divider()
                            Button("Remove from Archive", role: .destructive) {
                                browser.removeFromArchive(item)
                                revision += 1
                            }
                        }
                }
            }
        }
    }

    // MARK: History

    @ViewBuilder private var historyRows: some View {
        let store = browser.history(for: browser.currentSpace.profileID)
        let items = store.recent(matching: query)
        if items.isEmpty {
            Text(query.isEmpty ? "No history yet." : "Nothing matches.").foregroundStyle(.secondary)
        }
        ForEach(groups(items, by: \.lastVisit), id: \.title) { group in
            Section(group.title) {
                ForEach(group.items) { entry in
                    row(title: entry.title.isEmpty ? URLInput.display(entry.url) : entry.title, url: entry.url,
                        detail: entry.lastVisit.formatted(date: .omitted, time: .shortened))
                        .onTapGesture(count: 2) { open(entry.url) }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { open(entry.url) }
                        .contextMenu {
                            Button("Open in New Tab") { open(entry.url) }
                            Button("Copy Link") { copy(entry.url) }
                            Divider()
                            Button("Remove from History", role: .destructive) {
                                store.remove(entry.url)
                                revision += 1
                            }
                        }
                }
            }
        }
    }

    // MARK: Pieces

    private func row(title: String, url: URL, detail: String) -> some View {
        HStack(spacing: 10) {
            Group {
                if let icon = url.host().flatMap(Favicons.cached) {
                    Image(nsImage: icon).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Image(systemName: "globe").foregroundStyle(.secondary)
                }
            }
            .frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).lineLimit(1)
                Text(URLInput.display(url)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .contentShape(Rectangle())
        .help("Double-click to open")
    }

    private func filtered<T>(_ items: [T], title: KeyPath<T, String>, url: KeyPath<T, URL>) -> [T] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return items }
        return items.filter { Fuzzy.score(query, $0[keyPath: title]) >= 10 || Fuzzy.score(query, URLInput.display($0[keyPath: url])) >= 10 }
    }

    struct DayGroup<T> { var title: String; var items: [T] }

    /// Items by day: Today, Yesterday, then dates.
    private func groups<T>(_ items: [T], by date: KeyPath<T, Date>) -> [DayGroup<T>] {
        let calendar = Calendar.current
        var result: [DayGroup<T>] = []
        for item in items {
            let day = item[keyPath: date]
            let title = calendar.isDateInToday(day) ? "Today" : calendar.isDateInYesterday(day) ? "Yesterday"
                : day.formatted(date: .complete, time: .omitted)
            if result.last?.title == title { result[result.count - 1].items.append(item) } else { result.append(DayGroup(title: title, items: [item])) }
        }
        return result
    }

    private func reopen(_ item: ArchivedTab) {
        dismiss()
        browser.restore(item)
    }

    private func open(_ url: URL) {
        dismiss()
        browser.open(url, mode: .newTab)
    }

    private func copy(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }

    private func clear(since date: Date?) {
        browser.history(for: browser.currentSpace.profileID).clear(since: date)
        revision += 1
    }
}
