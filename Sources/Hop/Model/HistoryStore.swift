import Foundation

nonisolated struct HistoryEntry: Codable, Hashable, Identifiable, Sendable {
    var url: URL
    var title: String
    var lastVisit: Date
    var visits: Int
    var id: URL { url }
}

/// One profile's history. Kept in memory, written a few seconds after it changes.
final class HistoryStore {
    let profileID: UUID
    private var entries: [URL: HistoryEntry] = [:]
    /// What searching and completing compare against, worked out once per
    /// page rather than on every keystroke (see `index`).
    private(set) var indexed: [URL: Indexed]?

    struct Indexed: Sendable {
        var entry: HistoryEntry
        var title: [UInt8]
        var display: [UInt8]
        /// The site as completion offers it ("github.com", "example.com:8443"), and where it goes.
        var site: String
        var siteBytes: [UInt8]
        var siteURL: URL?
        var displayString: String
    }

    nonisolated private static func indexed(_ entry: HistoryEntry) -> Indexed {
        let display = URLInput.display(entry.url)
        var site = URLComponents()
        site.scheme = entry.url.scheme
        site.host = entry.url.host()
        site.port = entry.url.port
        site.path = "/"
        let siteURL = site.url
        let siteText = siteURL.map { URLInput.display($0) } ?? ""
        return Indexed(entry: entry, title: Fuzzy.bytes(entry.title), display: Fuzzy.bytes(display), site: siteText,
                       siteBytes: Fuzzy.bytes(siteText), siteURL: siteURL, displayString: display)
    }

    private var index: [URL: Indexed] {
        if let indexed { return indexed }
        let built = entries.mapValues(Self.indexed)
        indexed = built
        return built
    }

    /// Builds the search index off the main thread ahead of the first keystroke.
    func warm() {
        guard loaded, indexed == nil, !entries.isEmpty else { return }
        if Store.isScratch {
            _ = index
            return
        }
        let snapshot = entries
        let gen = generation
        Task { @MainActor [weak self] in
            let built = await Task.detached(priority: .utility) {
                snapshot.mapValues(Self.indexed)
            }.value
            guard let self, self.indexed == nil else { return }
            // A page changed meanwhile: this one is out of date.
            guard self.generation == gen else { return self.warm() }
            self.indexed = built
        }
    }

    /// Keeps the index current for one changed page, without rebuilding it all.
    private func reindex(_ key: URL) {
        generation += 1
        revision += 1
        // In place: through a variable, all of it would be copied for one page.
        indexed?[key] = entries[key].map(Self.indexed)
    }

    /// Many pages changed at once: the index is built again, ahead of the next keystroke.
    private func reindexAll() {
        indexed = nil
        generation += 1
        revision += 1
        warm()
    }

    /// Monotonic version bumped whenever history changes (or async load finishes).
    private(set) var revision = 0
    private var generation = 0
    private var loaded = false
    private var dirty = false
    private var cleared = false
    private var pendingClearSince: Date?
    private var pendingRemovedURLs: Set<URL> = []
    private var loadTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private static let limit = 20_000

    /// False for a private window's: kept in memory only, never read or written.
    let persistent: Bool

    init(profileID: UUID, persistent: Bool = true, asyncLoad: Bool = !Store.isScratch) {
        self.profileID = profileID
        self.persistent = persistent
        guard persistent else {
            loaded = true
            return
        }
        let url = Store.historyURL(profileID)
        // Unit tests stay synchronous by default; normal app launches read,
        // decode, and build the byte index off the main thread so startup stays instant.
        if !asyncLoad {
            loadSynchronously(from: url)
            return
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            loaded = true
            return
        }
        loaded = false
        loadTask = Task { @MainActor [weak self] in
            // Loaded already, by something that couldn't wait (finishLoading).
            guard !Task.isCancelled else { return }
            enum LoadOutcome: Sendable {
                case missing
                case readError
                case corrupt
                case ready([URL: HistoryEntry], [URL: Indexed])
            }
            let outcome = await Task.detached(priority: .utility) { () -> LoadOutcome in
                let data: Data
                do {
                    data = try Data(contentsOf: url)
                } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
                    return .missing
                } catch {
                    return .readError
                }
                guard let list = try? JSONDecoder().decode([HistoryEntry].self, from: data) else { return .corrupt }
                let decoded = Dictionary(list.map { ($0.url, $0) }) { a, b in a.lastVisit > b.lastVisit ? a : b }
                let built = decoded.mapValues(Self.indexed)
                return .ready(decoded, built)
            }.value
            guard let self, !self.loaded else { return }
            self.loadTask = nil
            switch outcome {
            case .missing:
                self.loaded = true
            case .readError, .corrupt:
                Store.setAside(url)
                self.loaded = true
            case .ready(let diskEntries, let diskIndex):
                self.applyLoaded(diskEntries, index: diskIndex)
            }
            if self.dirty { self.scheduleSave() }
        }
    }

    /// Awaits an in-flight async load (used by tests exercising the async path).
    func waitForLoad() async {
        await loadTask?.value
    }

    /// Loads now, for what can't wait for the background load.
    private func finishLoading() {
        loadTask?.cancel()
        loadTask = nil
        loadSynchronously(from: Store.historyURL(profileID))
    }

    private func loadSynchronously(from url: URL) {
        loaded = true
        guard let data = Store.read(url) else { return }
        guard let list = try? JSONDecoder().decode([HistoryEntry].self, from: data) else {
            Store.setAside(url)
            return
        }
        let diskEntries = Dictionary(list.map { ($0.url, $0) }) { a, b in a.lastVisit > b.lastVisit ? a : b }
        applyLoaded(diskEntries, index: nil)
    }

    /// Merges disk entries with any visits, removals, or clears that happened
    /// while the background load was still in flight.
    private func applyLoaded(_ diskEntries: [URL: HistoryEntry], index diskIndex: [URL: Indexed]?) {
        loaded = true
        defer {
            pendingClearSince = nil
            pendingRemovedURLs.removeAll()
            generation += 1
            revision += 1
        }
        if cleared { return }

        var merged = diskEntries
        var mergedIndex = diskIndex
        if let since = pendingClearSince {
            merged = merged.filter { $0.value.lastVisit < since }
            mergedIndex = nil
        }
        if !pendingRemovedURLs.isEmpty {
            for removed in pendingRemovedURLs {
                merged.removeValue(forKey: removed)
                mergedIndex?.removeValue(forKey: removed)
            }
        }
        if !entries.isEmpty {
            for (k, live) in entries {
                if var older = merged[k] {
                    older.visits += live.visits
                    older.lastVisit = max(older.lastVisit, live.lastVisit)
                    if !live.title.isEmpty { older.title = live.title }
                    merged[k] = older
                    mergedIndex?[k] = Self.indexed(older)
                } else {
                    merged[k] = live
                    mergedIndex?[k] = Self.indexed(live)
                }
            }
        }
        entries = merged
        indexed = mergedIndex
        if entries.count > Self.limit { pruneOldest() }
    }

    func record(_ url: URL, title: String) {
        guard let key = Self.key(url) else { return }
        var entry = entries[key] ?? HistoryEntry(url: key, title: "", lastVisit: .now, visits: 0)
        entry.visits += 1
        entry.lastVisit = .now
        if !title.isEmpty { entry.title = title }
        entries[key] = entry
        reindex(key)
        if entries.count > Self.limit { pruneOldest() }
        scheduleSave()
    }

    /// Brings in another browser's history. Returns how many pages are new.
    /// Its counts are totals, the same ones again each time you move over:
    /// the larger one is kept, not the sum.
    @discardableResult
    func merge(_ imported: [HistoryEntry]) -> Int {
        // Against what's saved, not only what's in memory so far: visits
        // made while it loads are added to it.
        if !loaded { finishLoading() }
        // Addresses that differ only by fragment are one page here.
        var pages: [URL: HistoryEntry] = [:]
        for entry in imported {
            guard let key = Self.key(entry.url) else { continue }
            guard var page = pages[key] else { pages[key] = entry; continue }
            page.visits += entry.visits
            page.lastVisit = max(page.lastVisit, entry.lastVisit)
            if page.title.isEmpty { page.title = entry.title }
            pages[key] = page
        }
        var added = 0
        for (key, entry) in pages {
            if var existing = entries[key] {
                existing.visits = max(existing.visits, entry.visits)
                existing.lastVisit = max(existing.lastVisit, entry.lastVisit)
                if existing.title.isEmpty { existing.title = entry.title }
                entries[key] = existing
            } else {
                entries[key] = HistoryEntry(url: key, title: entry.title, lastVisit: entry.lastVisit, visits: entry.visits)
                added += 1
            }
        }
        if entries.count > Self.limit { pruneOldest() } else { reindexAll() }
        scheduleSave()
        return added
    }

    /// The most recently visited pages, newest first; or, given a `query`,
    /// those with it in their title or address as typed, best match first.
    func recent(matching query: String = "", limit: Int = 300) -> [HistoryEntry] {
        let query = query.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty { return search(query, limit: limit, atLeast: Fuzzy.substring) }
        return Self.top(limit, of: entries.values) { $0.lastVisit.timeIntervalSinceReferenceDate }
    }

    /// The `limit` items that score highest, best first, without sorting them
    /// all. A nil score leaves an item out.
    private static func top<Items: Sequence>(_ limit: Int, of items: Items, by score: (Items.Element) -> Double?) -> [Items.Element] {
        var best: [(item: Items.Element, score: Double)] = []
        // The lowest score that can still make it.
        var least = -Double.infinity
        for item in items {
            guard let score = score(item), score > least else { continue }
            best.append((item, score))
            guard best.count / 2 >= limit else { continue }
            best.sort { $0.score > $1.score }
            best.removeLast(best.count - limit)
            least = best.last?.score ?? least
        }
        return best.sorted { $0.score > $1.score }.prefix(limit).map(\.item)
    }

    func remove(_ url: URL) {
        let removedLive = entries.removeValue(forKey: url) != nil
        if !loaded {
            pendingRemovedURLs.insert(url)
        } else if !removedLive {
            return
        }
        reindex(url)
        scheduleSave()
    }

    /// Forgets pages visited since `date` (all of them for nil).
    func clear(since date: Date?) {
        if let date {
            entries = entries.filter { $0.value.lastVisit < date }
            if !loaded {
                pendingClearSince = pendingClearSince.map { min($0, date) } ?? date
            }
        } else {
            cleared = true
            pendingClearSince = nil
            pendingRemovedURLs.removeAll()
            entries = [:]
        }
        reindexAll()
        scheduleSave()
    }

    func updateTitle(_ url: URL, _ title: String) {
        guard !title.isEmpty, let key = Self.key(url), var entry = entries[key], entry.title != title else { return }
        entry.title = title
        entries[key] = entry
        reindex(key)
        // Titles tick on some sites: a new title alone waits for the next save.
    }

    /// The best matches, best first: those scoring `atLeast` this much (see Fuzzy).
    func search(_ query: String, limit: Int, atLeast: Double = 0) -> [HistoryEntry] {
        let now = Date.now
        let wanted = Fuzzy.bytes(query)
        return Self.top(limit, of: index.values) { known in
            let match = max(Fuzzy.score(query: wanted, text: known.title), Fuzzy.score(query: wanted, text: known.display))
            guard match > 0, match >= atLeast else { return nil }
            let entry = known.entry
            let days = now.timeIntervalSince(entry.lastVisit) / 86_400
            return match * 3 + log2(Double(entry.visits) + 1) * 2 + max(0, 6 - days / 5)
        }.map(\.entry)
    }

    struct Completion {
        /// As shown in the field: "github.com", "example.com:8443/dashboard".
        let text: String
        /// Where it goes, with the scheme and port the site was visited on.
        let url: URL
    }

    /// The address to complete `typed` to, as browsers do in the address
    /// field: a site you visit often whose name starts with what's typed.
    /// Just the site (with its port) unless a path is being typed.
    func completion(for typed: String) -> Completion? {
        var prefix = typed.lowercased()
        guard !prefix.isEmpty, !prefix.contains(" "), !prefix.contains("://") else { return nil }
        let www = prefix.hasPrefix("www.")
        if www { prefix.removeFirst(4) }
        guard !prefix.isEmpty else { return nil }
        let wantsPath = prefix.contains("/")
        let now = Date.now
        var scores: [String: Double] = [:]
        var urls: [String: URL] = [:]
        let wanted = Array(prefix.utf8)
        for known in index.values {
            let entry = known.entry
            let candidate: String
            let url: URL
            if wantsPath {
                guard known.display.starts(with: wanted) else { continue }
                candidate = known.displayString
                url = entry.url
            } else {
                guard known.siteBytes.starts(with: wanted), let siteURL = known.siteURL else { continue }
                candidate = known.site
                url = siteURL
            }
            let days = now.timeIntervalSince(entry.lastVisit) / 86_400
            scores[candidate, default: 0] += log2(Double(entry.visits) + 1) + max(0, 4 - days / 7)
            // Several addresses can read the same (http and https): the https one wins.
            if urls[candidate] == nil || url.scheme == "https" { urls[candidate] = url }
        }
        guard let best = scores.max(by: { $0.value < $1.value || ($0.value == $1.value && $0.key.count > $1.key.count) })?.key,
              let url = urls[best]
        else { return nil }
        return Completion(text: www ? "www." + best : best, url: url)
    }

    /// The form an address is remembered in: http(s) only, no fragment, no password.
    nonisolated static func key(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        parts.fragment = nil
        parts.user = nil
        parts.password = nil
        return parts.url
    }

    private func pruneOldest() {
        let keep = entries.values.sorted { $0.lastVisit > $1.lastVisit }.prefix(Self.limit * 9 / 10)
        entries = Dictionary(keep.map { ($0.url, $0) }) { a, _ in a }
        reindexAll()
    }

    private func scheduleSave() {
        dirty = true
        guard loaded, saveTask == nil, persistent else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            // Saved already (saveNow), meanwhile.
            guard !Task.isCancelled, let self else { return }
            self.saveTask = nil
            guard self.persistent, self.loaded else { return }
            self.dirty = false
            Store.save(Array(self.entries.values), to: Store.historyURL(self.profileID))
        }
    }

    /// Saves now, as Hop quits (and in tests). Never overwrites on-disk history
    /// with an empty/partial snapshot if the initial async load hasn't finished yet.
    func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        guard persistent else { return }
        let url = Store.historyURL(profileID)
        if !loaded {
            // Nothing changed since launch while async load was in flight: leave
            // the existing file untouched rather than erasing it.
            guard dirty || cleared || pendingClearSince != nil || !pendingRemovedURLs.isEmpty else { return }
            finishLoading()
        }
        dirty = false
        Store.saveNow(Array(entries.values), to: url)
    }
}
