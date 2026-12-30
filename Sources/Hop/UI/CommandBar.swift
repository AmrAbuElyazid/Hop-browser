import SwiftUI

struct CommandItem: Identifiable {
    enum Kind {
        case go(URL), search(URL), suggestion(URL), history(URL)
        case command(CommandAction)
        case moveToSpace(UUID)
        case tab(BrowserTab)
        case archived(ArchivedTab)
    }

    let id: String
    let kind: Kind
    let title: String
    let subtitle: String
    let symbol: String
    var icon: NSImage?

    /// What the field shows when the arrows reach this row, to edit before
    /// going there: its whole address, or its search. Nil for a command, which
    /// has neither, and for the address already in the field.
    var editableText: String? {
        let url: URL?
        switch kind {
        case .go, .command, .moveToSpace: return nil
        case .search, .suggestion: return title
        case .history(let address): url = address
        case .tab(let tab): url = tab.url ?? tab.pinnedURL
        case .archived(let archived): url = archived.url
        }
        // Return would search for an address the field can't open (data:), sending it to the engine.
        guard let text = url?.absoluteString, URLInput.directURL(text) != nil else { return nil }
        return text
    }
}

/// What's been typed, and what the search engine suggests for it.
@Observable
final class CommandBarModel {
    #if DEBUG
    nonisolated(unsafe) static weak var debugCurrent: CommandBarModel?
    #endif

    var typed = ""
    /// The address it completes to, showing in the field with the added part selected.
    var completed: String?
    /// Where that completion goes (its real scheme and port).
    @ObservationIgnored var completion: HistoryStore.Completion?
    /// The chosen row, by identity: results arriving later don't move it
    /// onto something else. Nil: the top one.
    var selectedID: String?
    var suggestions: [String] = []
    /// What `suggestions` were for; they're shown while the next ones load.
    var suggestionsFor = ""
    @ObservationIgnored private var suggestTask: Task<Void, Never>?

    private struct CacheKey: Equatable {
        var typed: String
        var completed: String?
        var suggestions: [String]
        var suggestionsFor: String
        var mode: CommandBarMode
        var spaceID: UUID
        var selectedTabID: UUID?
        var tabsFingerprint: Int
        var archiveFingerprint: Int
        var historyRevision: Int
    }
    @ObservationIgnored private var cachedKey: CacheKey?
    @ObservationIgnored private var cachedItems: [CommandItem] = []

    init(typed: String = "") { self.typed = typed }

    /// Returns cached search results unless inputs, tabs, archive, or history changed,
    /// avoiding re-running fuzzy search across 20,000 history entries on Option/layout redraws.
    func items(in browser: Browser, mode: CommandBarMode) -> [CommandItem] {
        var tabHash = Hasher()
        for space in browser.spaces {
            tabHash.combine(space.id)
            for id in space.allTabIDs {
                tabHash.combine(id)
                if let tab = browser.tabs[id] {
                    tabHash.combine(tab.title)
                    tabHash.combine(tab.url?.absoluteString)
                }
            }
        }
        var archiveHash = Hasher()
        archiveHash.combine(browser.archive.count)
        if let first = browser.archive.first { archiveHash.combine(first.id) }
        let historyRev = browser.history(for: browser.currentSpace.profileID).revision
        let key = CacheKey(typed: typed, completed: completed, suggestions: suggestions,
                           suggestionsFor: suggestionsFor, mode: mode,
                           spaceID: browser.currentSpaceID,
                           selectedTabID: browser.currentSpace.selectedTabID,
                           tabsFingerprint: tabHash.finalize(),
                           archiveFingerprint: archiveHash.finalize(),
                           historyRevision: historyRev)
        if cachedKey == key { return cachedItems }
        let fresh = CommandSearch.items(for: self, in: browser, mode: mode)
        cachedKey = key
        cachedItems = fresh
        return fresh
    }

    func update(typed: String, completed: String?, browser: Browser) {
        self.typed = typed
        self.completed = completed
        selectedID = nil
        suggestTask?.cancel()
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard browser.settings.searchSuggestions, SearchSuggestions.shouldAsk(text) else {
            suggestions = []
            return
        }
        let engine = browser.settings.searchEngine
        suggestTask = Task { [weak self] in
            // Fast typists don't send a request per letter.
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            let results = await SearchSuggestions.fetch(text, engine: engine)
            guard !Task.isCancelled, let self else { return }
            self.suggestions = results
            self.suggestionsFor = text
        }
    }

    func cancel() { suggestTask?.cancel() }

    /// The chosen row's place in `items`; the top one if it's gone.
    func selection(in items: [CommandItem]) -> Int {
        selectedID.flatMap { id in items.firstIndex { $0.id == id } } ?? 0
    }

    /// The URL for the completion showing, if one is.
    var completedURL: URL? {
        guard let completed, let completion, completion.text.lowercased() == completed.lowercased() else {
            return completed.flatMap(URLInput.directURL)
        }
        return completion.url
    }
}

/// What the command bar offers for what's been typed: the address, a search,
/// the engine's suggestions, open tabs, history, and archived tabs.
enum CommandSearch {
    static func items(for model: CommandBarModel, in browser: Browser, mode: CommandBarMode = .newTab) -> [CommandItem] {
        let text = model.typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let space = browser.currentSpace
        let isSplit = mode.isSplit
        let onScreen = browser.shownTabs(in: space)

        guard !text.isEmpty else {
            if isSplit {
                // Most recent non-visible tab first, so ⌃⇧= ↩ splits with your previous tab.
                let candidates = space.allTabIDs.compactMap { browser.tabs[$0] }
                    .filter { !onScreen.contains($0.id) }
                let rank = Dictionary(space.recent.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { a, _ in a })
                return candidates.sorted { a, b in
                    let ra = rank[a.id] ?? Int.max
                    let rb = rank[b.id] ?? Int.max
                    if ra != rb { return ra < rb }
                    return a.lastActive > b.lastActive
                }
                .prefix(6)
                .map { tabItem($0, in: browser) }
            }
            return space.allTabIDs.compactMap { browser.tabs[$0] }
                .filter { $0.id != space.selectedTabID }
                .sorted { $0.lastActive > $1.lastActive }
                .prefix(6)
                .map { tabItem($0, in: browser) }
        }

        var items: [CommandItem] = []
        let engine = browser.settings.searchEngine
        var goURL: URL?
        if let url = model.completedURL ?? URLInput.directURL(text) {
            goURL = url
            items.append(CommandItem(id: "go", kind: .go(url), title: URLInput.display(url),
                                     subtitle: isSplit ? "Open in Split" : "Open", symbol: "globe",
                                     icon: url.host().flatMap(Favicons.cached)))
        }
        // A command named nearly in full goes first, so Return runs it; one
        // only partly typed ("new") comes after the search, so Return still searches.
        // Commands are omitted in .split mode since you're picking a page to split with.
        let commands = (!isSplit && goURL == nil) ? CommandAction.matching(text, in: browser) : []
        let spaceMoves = (!isSplit && goURL == nil) ? matchingSpaceMoves(text, in: browser) : []
        func item(_ action: CommandAction) -> CommandItem {
            CommandItem(id: "c-" + action.rawValue, kind: .command(action), title: action.title,
                        subtitle: action.shortcut, symbol: action.symbol)
        }
        let named = commands.filter { $0.isNamed(by: text) }
        let namedMoves = spaceMoves.filter(\.named).map(\.item)
        items += named.map(item)
        items += namedMoves
        if let url = engine.url(for: text) {
            items.append(CommandItem(id: "search", kind: .search(url), title: text,
                                     subtitle: "Search \(engine.name)", symbol: "magnifyingglass"))
        }
        // Your tabs, favorites and pinned tabs that match, asleep or not.
        // Those with what you typed in their name or address come straight
        // after the search: what you have beats what the engine suggests.
        // Looser matches (the letters scattered) come after the suggestions.
        // A favorite or pinned tab also matches by its own page, wherever it
        // has wandered since.
        let matchingTabs = browser.tabs.values.compactMap { tab -> (BrowserTab, Double)? in
            if isSplit && (onScreen.contains(tab.id) || tab.spaceID != space.id) { return nil }
            let score = max(Fuzzy.score(text, tab.displayTitle), Fuzzy.score(text, tab.url.map { URLInput.display($0) } ?? ""),
                            Fuzzy.score(text, tab.pinnedURL.map { URLInput.display($0) } ?? ""))
            return score > 0 ? (tab, score) : nil
        }.sorted { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            if a.0.isPinned != b.0.isPinned { return a.0.isPinned }
            return a.0.lastActive > b.0.lastActive
        }.prefix(5)
        items += matchingTabs.filter { $0.1 >= Fuzzy.substring }.map { tabItem($0.0, in: browser) }

        items += commands.filter { !named.contains($0) }.map(item)
        items += spaceMoves.filter { !$0.named }.map(\.item)

        // Last answer's suggestions stay up while the next load, if they still fit.
        let lower = text.lowercased()
        let asked = model.suggestionsFor.lowercased()
        if !asked.isEmpty, lower.hasPrefix(asked) || asked.hasPrefix(lower) {
            var seen: Set<String> = [lower]
            for suggestion in model.suggestions {
                let key = suggestion.lowercased()
                guard seen.insert(key).inserted, let url = engine.url(for: suggestion) else { continue }
                items.append(CommandItem(id: "s-" + key, kind: .suggestion(url), title: suggestion,
                                         subtitle: "", symbol: "magnifyingglass"))
                if seen.count > 5 { break }
            }
        }

        items += matchingTabs.filter { $0.1 < Fuzzy.substring }.map { tabItem($0.0, in: browser) }

        // History leaves out only what's offered above as a tab (a tab in
        // another space, or past the first few, still shows as history).
        var shown = Set(matchingTabs.compactMap { ($0.0.url ?? $0.0.pinnedURL).flatMap(HistoryStore.key) })
        if let goURL, let key = HistoryStore.key(goURL) { shown.insert(key) }
        items += browser.history(for: space.profileID).search(text, limit: 10)
            .filter { !shown.contains($0.url) }
            .prefix(5)
            .map { entry in
                CommandItem(id: "h-" + entry.url.absoluteString, kind: .history(entry.url),
                            title: entry.title.isEmpty ? URLInput.display(entry.url) : entry.title,
                            subtitle: URLInput.display(entry.url), symbol: "clock",
                            icon: entry.url.host().flatMap(Favicons.cached))
            }

        // A page archived again and again is one row: its latest copy that
        // matches. The archive is newest first.
        var listed: Set<URL> = []
        let matchingArchive = browser.archive.compactMap { archived -> (ArchivedTab, Double)? in
            let score = max(Fuzzy.score(text, archived.title), Fuzzy.score(text, URLInput.display(archived.url)))
            return score > 0 && listed.insert(archived.url).inserted ? (archived, score) : nil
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
        // Which of yours it is: a favorite, a pinned tab, or one of Today's.
        let kind = browser.isFavorite(tab) ? "Favorite · " : tab.isPinned ? "Pinned · " : ""
        let url = tab.url ?? tab.pinnedURL
        return CommandItem(id: "t-" + tab.id.uuidString, kind: .tab(tab), title: tab.displayTitle,
                           subtitle: kind + elsewhere + (url.map { URLInput.display($0) } ?? ""),
                           symbol: browser.isFavorite(tab) ? "star" : tab.isPinned ? "pin" : "square.on.square",
                           icon: tab.favicon)
    }

    private static func matchingSpaceMoves(_ text: String, in browser: Browser) -> [(item: CommandItem, named: Bool)] {
        guard !browser.isPrivate, browser.activeLittleID == nil, browser.selectedTab != nil, text.count >= 4 else { return [] }
        let targets = browser.spaces.filter { $0.id != browser.currentSpaceID }
        guard !targets.isEmpty else { return [] }
        let typed = text.lowercased().trimmingCharacters(in: .whitespaces)
        guard typed.contains("move") else { return [] }
        let isSplit = browser.visibleSplit != nil
        let noun = isSplit ? "Split View" : "Tab"
        return targets.compactMap { space -> (CommandItem, Double, Bool)? in
            let name = space.name
            let title = "Move \(noun) to “\(name)”"
            let phrases = ["move \(noun.lowercased()) to \(name)", "move to \(name)", "move to space \(name)"]
            let score = phrases.map { Fuzzy.score(text, $0) }.max() ?? 0
            guard score >= 12 else { return nil }
            let named = phrases.contains { phrase in
                phrase.lowercased().hasPrefix(typed) && Double(typed.count) >= Double(phrase.count) * 0.6
            } || (typed.hasPrefix("move") && typed.contains(name.lowercased()))
            let item = CommandItem(id: "m-" + space.id.uuidString, kind: .moveToSpace(space.id), title: title,
                                   subtitle: "Space", symbol: "arrow.right.circle", icon: space.tint.menuDotImage)
            return (item, score, named)
        }
        .sorted { $0.1 > $1.1 }
        .prefix(3)
        .map { ($0.0, $0.2) }
    }
}

struct CommandBar: View {
    @Environment(Browser.self) private var browser
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    let mode: CommandBarMode
    /// The current address, for ⌘L.
    let initialText: String
    @State private var model: CommandBarModel
    /// The page's distance from the window's sides (the sidebar's on the
    /// left): the bar sits over the page, where a new tab's field is.
    let page: (leading: CGFloat, trailing: CGFloat)
    /// True while ⌥ is held in `.newTab` mode (⌥↩ opens in Split View).
    @State private var optionHeld = false
    @State private var appeared = false

    init(mode: CommandBarMode, initialText: String, page: (leading: CGFloat, trailing: CGFloat) = (0, 0)) {
        self.mode = mode
        self.initialText = initialText
        self.page = page
        _model = State(initialValue: CommandBarModel(typed: initialText))
    }

    /// Where the field's middle goes in a window `height` tall: the bar is in
    /// the middle as it looks with six rows (⌘T's recent tabs), and the field
    /// stays put while the list below it grows and shrinks with what's typed.
    /// A new tab's field (EmptyTabView) sits here too, so it opens in place.
    static func fieldMiddle(in height: CGFloat) -> CGFloat {
        max(51, height / 2 - (1 + 6 * (CommandRow.height + 2) + 12) / 2)
    }

    /// The bar's width over a page `width` wide: as wide as fits, up to 640
    /// (a Little Hop window can be narrow).
    static func width(over width: CGFloat) -> CGFloat {
        min(640, max(280, width - 40))
    }

    private var opensInSplit: Bool { mode.isSplit || (mode == .newTab && optionHeld && browser.selectedTab != nil) }

    private func willSplit(_ item: CommandItem) -> Bool {
        guard opensInSplit else { return false }
        let replacing: UUID? = if case .split(let id) = mode { id } else { nil }
        switch item.kind {
        case .command, .moveToSpace:
            return false
        case .tab(let tab):
            guard tab.spaceID == browser.currentSpaceID else { return false }
            if replacing == nil, browser.visibleSplit?.tabs.contains(where: { $0 === tab }) == true { return false }
            return true
        default:
            return true
        }
    }

    var body: some View {
        let items = model.items(in: browser, mode: mode)
        GeometryReader { geometry in
            // Reckoned on the whole window, title bar too, as the page is;
            // this view starts below the title bar.
            let titleBar = geometry.safeAreaInsets.top
            let top = Self.fieldMiddle(in: geometry.size.height + titleBar) - titleBar - 27
            panel(items: items,
                  top: top,
                  // What's left of the window below the field, so the list scrolls instead of running off it.
                  room: max(120, geometry.size.height - top - 54 - 24),
                  width: Self.width(over: geometry.size.width - page.leading - page.trailing))
        }
        .background(WindowEventWatch(kinds: [.flagsChanged]) { event, _ in
            optionHeld = event.modifierFlags.contains(.option)
            return false
        })
        .onAppear {
            optionHeld = NSEvent.modifierFlags.contains(.option)
            withAnimation(Motion.settle ?? Motion.fade) { appeared = true }
            #if DEBUG
            CommandBarModel.debugCurrent = model
            #endif
        }
        .onDisappear { model.cancel() }
    }

    private func panel(items: [CommandItem], top: CGFloat, room: CGFloat, width: CGFloat) -> some View {
        let symbol: String = switch mode {
        case .editCurrent: "globe"
        case .split: "rectangle.split.2x1"
        case .newTab: "magnifyingglass"
        }
        let placeholder: String = switch mode {
        case .split(let replacing): replacing == nil ? "Open in Split View…" : "Replace Pane With…"
        case .newTab, .editCurrent: "Search or enter address"
        }
        return ZStack(alignment: .top) {
            Color.black.opacity(appeared ? 0.08 : 0)
                .animation(Motion.quick ?? Motion.fade, value: appeared)
                .contentShape(Rectangle())
                .onTapGesture { browser.commandBar = nil }
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: symbol)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(browser.currentSpace.tint.color)
                    FocusField(name: "commandbar", text: initialText, placeholder: placeholder,
                               fontSize: 19,
                               complete: { typed in
                                   guard browser.settings.completeAddresses else { return nil }
                                   let completion = browser.history(for: browser.currentSpace.profileID).completion(for: typed)
                                   model.completion = completion
                                   return completion?.text
                               },
                               onChange: { typed, completed in model.update(typed: typed, completed: completed, browser: browser) },
                               // Keys typed fast can arrive before a redraw, so they read the results afresh.
                               onCommand: { selector in handle(selector, items: model.items(in: browser, mode: mode)) },
                               onMove: { step in move(step, in: model.items(in: browser, mode: mode)) })
                        .testLabel("commandfield")
                }
                .padding(.horizontal, 16)
                .frame(height: 54)
                if !items.isEmpty {
                    let selection = model.selection(in: items)
                    let itemIDs = items.map(\.id)
                    Divider().opacity(0.5)
                    ScrollViewReader { scroller in
                        ScrollView(.vertical) {
                            VStack(spacing: 2) {
                                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                    CommandRow(item: item, selected: index == selection, splitHint: willSplit(item))
                                        .id(item.id)
                                        .onTapGesture { run(item, asSplit: opensInSplit) }
                                        .accessibilityElement(children: .combine)
                                        .accessibilityAddTraits(index == selection ? [.isButton, .isSelected] : .isButton)
                                        .accessibilityAction { run(item, asSplit: opensInSplit) }
                                }
                            }
                            .padding(6)
                            .background(alignment: .topLeading) {
                                if items.indices.contains(selection) {
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .fill(browser.currentSpace.tint.color.opacity(0.24))
                                        .frame(height: CommandRow.height)
                                        .padding(.horizontal, 6)
                                        .offset(y: HighlightMath.offset(index: selection, row: CommandRow.height, spacing: 2, inset: 6))
                                        .allowsHitTesting(false)
                                        .animation(Motion.snap, value: selection)
                                        .transaction(value: itemIDs) {
                                            $0.disablesAnimations = true
                                            $0.animation = nil
                                        }
                                }
                            }
                        }
                        .scrollIndicators(.never)
                        .frame(height: min(CGFloat(items.count) * (CommandRow.height + 2) + 12, room))
                        .onChange(of: model.selectedID) {
                            if let id = model.selectedID { scroller.scrollTo(id) }
                        }
                    }
                }
            }
            .frame(width: width)
            .background(Color(nsColor: .windowBackgroundColor).opacity(0.63), in: .rect(cornerRadius: 18))
            .glassEffect(.regular, in: .rect(cornerRadius: 18))
            .shadow(color: .black.opacity(0.18), radius: 30, y: 12)
            .scaleEffect(appeared || Motion.reduced ? 1 : 0.98, anchor: .top)
            .opacity(appeared ? 1 : 0)
            .padding(.top, top)
            .offset(x: (page.leading - page.trailing) / 2, y: appeared || Motion.reduced ? 0 : -6)
        }
    }

    private func handle(_ selector: Selector, items: [CommandItem]) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)),
             #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            if items.indices.contains(model.selection(in: items)) {
                let split = mode.isSplit || (mode == .newTab && NSEvent.modifierFlags.contains(.option) && browser.selectedTab != nil)
                run(items[model.selection(in: items)], asSplit: split)
            }
        case #selector(NSResponder.cancelOperation(_:)):
            browser.commandBar = nil
        default:
            return false
        }
        return true
    }

    /// Chooses the next row or the one before, and gives what the field shows
    /// for it: nil (what was typed) on the top row, which is what was typed.
    private func move(_ step: Int, in items: [CommandItem]) -> String? {
        guard !items.isEmpty else { return nil }
        // Suggestions still on their way would change the list being gone through.
        model.cancel()
        let next = (model.selection(in: items) + step + items.count) % items.count
        model.selectedID = items[next].id
        return next == 0 ? nil : items[next].editableText
    }

    private func run(_ item: CommandItem, asSplit: Bool = false) {
        // From a Little Hop window, anything opening or choosing a tab of the
        // main window brings that window forward, where it happens.
        let opensInMain: Bool = switch item.kind {
        case .tab, .archived: true
        case .go, .search, .suggestion, .history: mode != .editCurrent
        case .command, .moveToSpace: false
        }
        if browser.activeLittleID != nil, opensInMain { openWindow(id: "main") }
        let replacing: UUID? = if case .split(let id) = mode { id } else { nil }
        let effectiveMode: CommandBarMode = asSplit && !mode.isSplit ? .split() : mode
        switch item.kind {
        case .go(let url), .search(let url), .suggestion(let url), .history(let url):
            browser.open(url, mode: effectiveMode)
        case .tab(let tab):
            browser.commandBar = nil
            if effectiveMode.isSplit, tab.spaceID == browser.currentSpaceID, browser.selectedTab != nil {
                if replacing == nil, browser.visibleSplit?.tabs.contains(where: { $0 === tab }) == true {
                    browser.focusPane(tab)
                } else {
                    let placement: SplitPlacement = replacing.map { .replace($0) } ?? .trailing
                    browser.openInSplit(tab, placement: placement, focusIncoming: true)
                }
            } else {
                browser.select(tab)
            }
        case .archived(let archived):
            if effectiveMode.isSplit, browser.selectedTab != nil {
                browser.archive.removeAll { $0.id == archived.id }
                browser.commandBar = nil
                let placement: SplitPlacement = replacing.map { .replace($0) } ?? .trailing
                browser.openNewTabInSplit(archived.url, placement: placement)
            } else {
                browser.restore(archived)
            }
        case .command(let action):
            browser.commandBar = nil
            perform(action)
        case .moveToSpace(let spaceID):
            browser.commandBar = nil
            guard let target = browser.space(spaceID) else { return }
            if let split = browser.visibleSplit {
                browser.moveToSpace(.split(split.id), to: target)
            } else if let tab = browser.selectedTab {
                browser.moveToSpace(.tab(tab.id), to: target)
            }
        }
    }

    private func perform(_ action: CommandAction) {
        let tab = browser.selectedTab
        switch action {
        // A private window has no spaces to share: the new one is over the first window's.
        case .newWindow: if browser.isPrivate { openWindow(id: "window", value: UUID()) } else { browser.openNewWindow() }
        case .newPrivateWindow: openWindow(id: "private")
        case .newSpace: browser.creatingSpace = true
        case .newFolder: browser.newFolder()
        case .archiveTab: if let tab { browser.askToArchive(tab) }
        case .pinTab: browser.togglePinSelected()
        case .addToFavorites: if let tab { browser.addToFavorites(tab) }
        case .copyURL: browser.copySelectedURL()
        case .toggleSidebar: browser.toggleSidebar()
        case .reader: browser.toggleReader()
        case .savePage: browser.savePage()
        case .printPage: browser.printPage()
        case .cast: browser.cast()
        case .translate: browser.toggleTranslation()
        case .viewSource: browser.toggleSource()
        case .floatVideo: browser.toggleFloatingVideo()
        case .openSplit: browser.showCommandBar(.split())
        case .separateSplit: browser.separateFocusedPane()
        case .swapPanes: browser.swapPanes()
        case .reopenClosed: browser.reopenClosed()
        case .clearToday: browser.confirmClearToday()
        case .moveOver: browser.importing = true
        case .library: browser.showingLibrary = true
        case .settings: openSettings()
        case .makeDefaultBrowser: DefaultBrowser.shared.makeDefault()
        }
    }
}

struct CommandRow: View {
    let item: CommandItem
    let selected: Bool
    var splitHint = false

    static let height: CGFloat = 46
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let icon = item.icon {
                    Image(nsImage: icon).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Image(systemName: item.symbol).foregroundStyle(.secondary)
                }
            }
            .frame(width: 16, height: 16)
            .frame(width: 28, height: 28)
            .background(.primary.opacity(0.055), in: .rect(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.system(size: 13.5, weight: .medium))
                if !item.subtitle.isEmpty {
                    Text(item.subtitle).font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            if selected {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        Text(hint).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
                        KeyHint(text: "↩")
                    }
                    KeyHint(text: "↩")
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: Self.height)
        .background(.primary.opacity(hovering && !selected ? 0.055 : 0), in: .rect(cornerRadius: 9))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    private var hint: String {
        if splitHint {
            switch item.kind {
            case .command: return "Run"
            case .moveToSpace: return "Move"
            default: return "Split"
            }
        }
        switch item.kind {
        case .tab: return "Switch"
        case .command: return "Run"
        case .moveToSpace: return "Move"
        case .archived: return "Reopen"
        case .search, .suggestion: return "Search"
        default: return "Open"
        }
    }
}
