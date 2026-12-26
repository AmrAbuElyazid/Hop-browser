import SwiftUI

/// The Library (⌘Y): tabs that archived themselves, and history, by day.
struct LibraryView: View {
    @Environment(Browser.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @State private var page = Page.archive
    @State private var query = ""
    @State private var selected: Entry?
    /// How many pages of history are listed; raised as the last one comes into view.
    @State private var shown = batch
    /// Raised when history changes here: its store isn't observed.
    @State private var revision = 0
    @State private var confirmingClear = false
    @FocusState private var searching: Bool
    @FocusState private var listFocused: Bool
    private static let batch = 300

    enum Page: String, CaseIterable, Identifiable {
        case archive = "Archived", history = "History"
        var id: String { rawValue }
    }

    /// A row, as the list's selection knows it.
    private enum Entry: Hashable {
        case archived(UUID), visited(URL)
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
                .testLabel("librarypage")
                TextField("Search", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .focused($searching)
                    .onKeyPress(.downArrow) {
                        // While an input method composes, Down picks from its list.
                        let composing = (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() ?? false
                        guard !composing, let first = entries.first else { return .ignored }
                        selected = selected ?? first
                        listFocused = true
                        return .handled
                    }
                    .onSubmit { if !needle.isEmpty, let first = entries.first { open(first) } }
                if page == .history {
                    Button("Clear…") { confirmingClear = true }
                }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(14)
            Divider()
            List(selection: $selected) {
                switch page {
                case .archive: archiveRows
                case .history: historyRows
                }
            }
            .listStyle(.inset)
            // Another page or search starts at the top.
            .id([page.rawValue, needle])
            .focused($listFocused)
            .contextMenu(forSelectionType: Entry.self) { picked in
                if let entry = picked.first { menu(for: entry) }
            } primaryAction: { picked in
                if let entry = picked.first { open(entry) }
            }
        }
        .frame(width: 640, height: 520)
        .onChange(of: [page.rawValue, needle]) {
            selected = nil
            shown = Self.batch
        }
        .onChange(of: browser.libraryFindRequests) { searching = true }
        .confirmationDialog("Clear history for this space’s profile?", isPresented: $confirmingClear) {
            Button("The Last Hour") { clear(since: Date.now.addingTimeInterval(-3600)) }
            Button("Today") { clear(since: Calendar.current.startOfDay(for: .now)) }
            Button("All History", role: .destructive) { clear(since: nil) }
        } message: {
            Text("Pages you visited in that time are forgotten. Open tabs and the archive stay.")
        }
    }

    /// What's searched for, without the spaces around it.
    private var needle: String { query.trimmingCharacters(in: .whitespaces) }

    // MARK: Archived tabs

    private var archived: [ArchivedTab] {
        guard !needle.isEmpty else { return browser.archive }
        return browser.archive.filter {
            Fuzzy.score(needle, $0.title) >= Fuzzy.substring || Fuzzy.score(needle, URLInput.display($0.url)) >= Fuzzy.substring
        }
    }

    @ViewBuilder private var archiveRows: some View {
        let items = archived
        if items.isEmpty {
            Text(browser.archive.isEmpty ? "Tabs you don’t pin archive themselves after a while, and wait here."
                                         : "Nothing matches.").foregroundStyle(.secondary)
        }
        ForEach(groups(items, by: \.archivedAt), id: \.title) { group in
            Section(group.title) {
                ForEach(group.items) { item in
                    row(.archived(item.id), title: item.title, url: item.url,
                        detail: [browser.space(item.spaceID)?.name, item.archivedAt.formatted(date: .omitted, time: .shortened)]
                            .compactMap { $0 }.joined(separator: " · "))
                }
            }
        }
    }

    // MARK: History

    private var store: HistoryStore { browser.history(for: browser.currentSpace.profileID) }

    @ViewBuilder private var historyRows: some View {
        let _ = revision
        let items = store.recent(matching: needle, limit: shown)
        if items.isEmpty {
            Text(needle.isEmpty ? "No history yet." : "Nothing matches.").foregroundStyle(.secondary)
        }
        if needle.isEmpty {
            ForEach(groups(items, by: \.lastVisit), id: \.title) { group in
                Section(group.title) {
                    ForEach(group.items) { visit($0, isLast: $0.url == items.last?.url) }
                }
            }
        } else {
            // Best match first, so each says its day.
            ForEach(items) { visit($0, isLast: $0.url == items.last?.url) }
        }
    }

    private func visit(_ entry: HistoryEntry, isLast: Bool) -> some View {
        row(.visited(entry.url), title: entry.title.isEmpty ? URLInput.display(entry.url) : entry.title, url: entry.url,
            detail: entry.lastVisit.formatted(date: needle.isEmpty ? .omitted : .abbreviated, time: .shortened))
            .onAppear { if isLast { shown += Self.batch } }
    }

    // MARK: Pieces

    private func row(_ entry: Entry, title: String, url: URL, detail: String) -> some View {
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
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open(entry) }
        .tag(entry)
    }

    @ViewBuilder private func menu(for entry: Entry) -> some View {
        switch entry {
        case .archived(let id):
            if let item = browser.archive.first(where: { $0.id == id }) {
                Button("Reopen") { open(entry) }
                Button("Copy Link") { copy(item.url) }
                Divider()
                Button("Remove from Archive", role: .destructive) { remove(entry) }
            }
        case .visited(let url):
            Button("Open in New Tab") { open(entry) }
            Button("Copy Link") { copy(url) }
            Divider()
            Button("Remove from History", role: .destructive) { remove(entry) }
        }
    }

    /// The rows in order, for the keys.
    private var entries: [Entry] {
        switch page {
        case .archive: archived.map { .archived($0.id) }
        case .history: store.recent(matching: needle, limit: shown).map { .visited($0.url) }
        }
    }

    struct DayGroup<T> { var title: String; var items: [T] }

    /// Items by day: Today, Yesterday, then dates.
    private func groups<T>(_ items: [T], by date: KeyPath<T, Date>) -> [DayGroup<T>] {
        let calendar = Calendar.current
        var result: [DayGroup<T>] = []
        for item in items {
            let day = item[keyPath: date]
            if let last = result.last?.items.last, calendar.isDate(day, inSameDayAs: last[keyPath: date]) {
                result[result.count - 1].items.append(item)
                continue
            }
            let title = calendar.isDateInToday(day) ? "Today" : calendar.isDateInYesterday(day) ? "Yesterday"
                : day.formatted(date: .complete, time: .omitted)
            result.append(DayGroup(title: title, items: [item]))
        }
        return result
    }

    private func open(_ entry: Entry) {
        dismiss()
        switch entry {
        case .archived(let id): if let item = browser.archive.first(where: { $0.id == id }) { browser.restore(item) }
        case .visited(let url): browser.open(url, mode: .newTab)
        }
    }

    private func remove(_ entry: Entry) {
        // The arrows go on from the row that takes its place.
        if selected == entry {
            let rows = entries
            let at = rows.firstIndex(of: entry) ?? 0
            selected = rows.dropFirst(at + 1).first ?? rows.prefix(at).last
        }
        switch entry {
        case .archived(let id): if let item = browser.archive.first(where: { $0.id == id }) { browser.removeFromArchive(item) }
        case .visited(let url): store.remove(url)
        }
        revision += 1
    }

    private func copy(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }

    private func clear(since date: Date?) {
        store.clear(since: date)
        selected = nil
        revision += 1
    }
}
