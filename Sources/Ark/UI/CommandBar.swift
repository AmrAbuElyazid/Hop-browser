import SwiftUI

struct CommandItem: Identifiable {
    enum Kind {
        case go(URL), search(URL), history(URL)
        case tab(BrowserTab)
        case archived(ArchivedTab)
    }

    let id: String
    let kind: Kind
    let title: String
    let subtitle: String
    let symbol: String
    var icon: NSImage?
}

/// What the command bar offers for what's been typed: the address itself, a
/// search, open tabs, history, and archived tabs.
enum CommandSearch {
    static func items(for raw: String, in browser: Browser) -> [CommandItem] {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let space = browser.currentSpace

        guard !text.isEmpty else {
            return space.allTabIDs.compactMap { browser.tabs[$0] }
                .filter { $0.id != space.selectedTabID }
                .sorted { $0.lastActive > $1.lastActive }
                .prefix(6)
                .map { tabItem($0, in: browser) }
        }

        var items: [CommandItem] = []
        let engine = browser.settings.searchEngine
        if let url = URLInput.directURL(text) {
            items.append(CommandItem(id: "go", kind: .go(url), title: URLInput.display(url),
                                     subtitle: "Open", symbol: "globe"))
        }
        if let url = engine.url(for: text) {
            items.append(CommandItem(id: "search", kind: .search(url), title: text,
                                     subtitle: "Search \(engine.name)", symbol: "magnifyingglass"))
        }

        let matchingTabs = browser.tabs.values.compactMap { tab -> (BrowserTab, Double)? in
            let score = max(Fuzzy.score(text, tab.displayTitle), Fuzzy.score(text, tab.url.map { URLInput.display($0) } ?? ""))
            return score > 0 ? (tab, score) : nil
        }
        items += matchingTabs.sorted { $0.1 > $1.1 }.prefix(5).map { tabItem($0.0, in: browser) }

        let open = Set(browser.tabs.values.compactMap { $0.url.flatMap(HistoryStore.key) })
        items += browser.history(for: space.profileID).search(text, limit: 10)
            .filter { !open.contains($0.url) }
            .prefix(6)
            .map { entry in
                CommandItem(id: "h-" + entry.url.absoluteString, kind: .history(entry.url),
                            title: entry.title.isEmpty ? URLInput.display(entry.url) : entry.title,
                            subtitle: URLInput.display(entry.url), symbol: "clock",
                            icon: entry.url.host().flatMap(Favicons.cached))
            }

        let matchingArchive = browser.archive.compactMap { archived -> (ArchivedTab, Double)? in
            let score = max(Fuzzy.score(text, archived.title), Fuzzy.score(text, URLInput.display(archived.url)))
            return score > 0 ? (archived, score) : nil
        }
        items += matchingArchive.sorted { $0.1 > $1.1 }.prefix(3).map { archived, _ in
            CommandItem(id: "a-" + archived.id.uuidString, kind: .archived(archived), title: archived.title,
                        subtitle: "Archived · " + URLInput.display(archived.url), symbol: "archivebox",
                        icon: archived.url.host().flatMap(Favicons.cached))
        }
        return items
    }

    static func tabItem(_ tab: BrowserTab, in browser: Browser) -> CommandItem {
        let elsewhere = tab.spaceID == browser.currentSpaceID ? "" : (browser.space(tab.spaceID)?.name ?? "") + " · "
        return CommandItem(id: "t-" + tab.id.uuidString, kind: .tab(tab), title: tab.displayTitle,
                           subtitle: elsewhere + (tab.url.map { URLInput.display($0) } ?? ""),
                           symbol: "square.on.square", icon: tab.favicon)
    }
}

struct CommandBar: View {
    @Environment(Browser.self) private var browser
    let mode: CommandBarMode
    @State private var text = ""
    @State private var selection = 0
    @FocusState private var focused: Bool

    var body: some View {
        GeometryReader { geometry in
            panel(items: CommandSearch.items(for: text, in: browser),
                  // What's left of the window below the field, so the list scrolls instead of running off it.
                  room: max(120, geometry.size.height - 110 - 54 - 40))
        }
        .onAppear {
            if mode == .editCurrent, let url = browser.selectedTab?.url { text = url.absoluteString }
            focused = true
        }
        .onChange(of: text) { selection = 0 }
    }

    private func panel(items: [CommandItem], room: CGFloat) -> some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.08)
                .contentShape(Rectangle())
                .onTapGesture { browser.commandBar = nil }
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: mode == .editCurrent ? "globe" : "magnifyingglass")
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                    TextField("Search or enter address", text: $text)
                        .textFieldStyle(.plain)
                        .font(.system(size: 19))
                        .focused($focused)
                        .onSubmit { run(items) }
                        .onKeyPress(.downArrow) { move(1, in: items); return .handled }
                        .onKeyPress(.upArrow) { move(-1, in: items); return .handled }
                        .onKeyPress(.escape) { browser.commandBar = nil; return .handled }
                }
                .padding(.horizontal, 16)
                .frame(height: 54)
                if !items.isEmpty {
                    Divider().opacity(0.5)
                    ScrollViewReader { scroller in
                        ScrollView(.vertical) {
                            VStack(spacing: 2) {
                                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                    CommandRow(item: item, selected: index == selection)
                                        .id(item.id)
                                        .onTapGesture { run(item) }
                                }
                            }
                            .padding(6)
                        }
                        .scrollIndicators(.never)
                        .frame(height: min(CGFloat(items.count) * 36 + 12, room))
                        .onChange(of: selection) {
                            if items.indices.contains(selection) { scroller.scrollTo(items[selection].id) }
                        }
                    }
                }
            }
            .frame(width: 640)
            .glassEffect(.regular, in: .rect(cornerRadius: 18))
            .shadow(color: .black.opacity(0.18), radius: 30, y: 12)
            .padding(.top, 110)
        }
    }

    private func move(_ step: Int, in items: [CommandItem]) {
        guard !items.isEmpty else { return }
        selection = (selection + step + items.count) % items.count
    }

    private func run(_ items: [CommandItem]) {
        guard items.indices.contains(selection) else { return }
        run(items[selection])
    }

    private func run(_ item: CommandItem) {
        switch item.kind {
        case .go(let url), .search(let url), .history(let url):
            browser.open(url, mode: mode)
        case .tab(let tab):
            browser.commandBar = nil
            browser.select(tab)
        case .archived(let archived):
            browser.restore(archived)
        }
    }
}

struct CommandRow: View {
    let item: CommandItem
    let selected: Bool

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let icon = item.icon {
                    Image(nsImage: icon).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Image(systemName: item.symbol).foregroundStyle(.secondary)
                }
            }
            .frame(width: 16, height: 16)
            Text(item.title)
                .font(.system(size: 13.5))
                .lineLimit(1)
            Text(item.subtitle)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
            if selected {
                Text(hint).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(Color.accentColor.opacity(selected ? 0.22 : 0)))
        .contentShape(Rectangle())
    }

    private var hint: String {
        switch item.kind {
        case .tab: "Switch to Tab"
        case .archived: "Reopen"
        default: "↩"
        }
    }
}
