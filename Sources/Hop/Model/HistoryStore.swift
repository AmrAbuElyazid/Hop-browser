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
    private var indexed: [URL: Indexed]?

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
        guard indexed == nil, !entries.isEmpty else { return }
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
            guard let self, self.indexed == nil, self.generation == gen else { return }
            self.indexed = built
        }
    }

    /// Keeps the index current for one changed page, without rebuilding it all.
    private func reindex(_ key: URL) {
        generation += 1
        guard var current = indexed else { return }
        current[key] = entries[key].map(Self.indexed)
        indexed = current
    }
    private var generation = 0
    private var cleared = false
    private var saveTask: Task<Void, Never>?
    private static let limit = 20_000

    /// False for a private window's: kept in memory only, never read or written.
    let persistent: Bool

    init(profileID: UUID, persistent: Bool = true) {
        self.profileID = profileID
        self.persistent = persistent
        guard persistent else { return }
        let url = Store.historyURL(profileID)
        // Unit tests stay synchronous; normal app launches read, decode, and
        // build the byte index off the main thread so startup stays instant.
        if Store.isScratch {
            guard let data = Store.read(url) else { return }
            guard let list = try? JSONDecoder().decode([HistoryEntry].self, from: data) else {
                Store.setAside(url)
                return
            }
            entries = Dictionary(list.map { ($0.url, $0) }) { a, b in a.lastVisit > b.lastVisit ? a : b }
            return
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        Task { @MainActor [weak self] in
            enum LoadOutcome: Sendable {
                case missing
                case unreadable
                case ready([URL: HistoryEntry], [URL: Indexed])
            }
            let outcome = await Task.detached(priority: .utility) { () -> LoadOutcome in
                guard let data = try? Data(contentsOf: url) else { return .missing }
                guard let list = try? JSONDecoder().decode([HistoryEntry].self, from: data) else { return .unreadable }
                let loaded = Dictionary(list.map { ($0.url, $0) }) { a, b in a.lastVisit > b.lastVisit ? a : b }
                let built = loaded.mapValues(Self.indexed)
                return .ready(loaded, built)
            }.value
            guard let self else { return }
            switch outcome {
            case .missing:
                return
            case .unreadable:
                Store.setAside(url)
                return
            case .ready(let loaded, let built):
                guard !self.cleared else { return }
                if self.entries.isEmpty {
                    self.entries = loaded
                    self.indexed = built
                } else {
                    // Merge any visits recorded during those first milliseconds.
                    var merged = loaded
                    var mergedIndex = built
                    for (k, live) in self.entries {
                        if var older = merged[k] {
                            older.visits += live.visits
                            older.lastVisit = max(older.lastVisit, live.lastVisit)
                            if !live.title.isEmpty { older.title = live.title }
                            merged[k] = older
                            mergedIndex[k] = Self.indexed(older)
                        } else {
                            merged[k] = live
                            mergedIndex[k] = Self.indexed(live)
                        }
                    }
                    self.entries = merged
                    self.indexed = mergedIndex
                }
            }
        }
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
    @discardableResult
    func merge(_ imported: [HistoryEntry]) -> Int {
        var added = 0
        for entry in imported {
            guard let key = Self.key(entry.url) else { continue }
            if var existing = entries[key] {
                existing.visits += entry.visits
                existing.lastVisit = max(existing.lastVisit, entry.lastVisit)
                if existing.title.isEmpty { existing.title = entry.title }
                entries[key] = existing
            } else {
                entries[key] = HistoryEntry(url: key, title: entry.title, lastVisit: entry.lastVisit, visits: entry.visits)
                added += 1
            }
        }
        if entries.count > Self.limit { pruneOldest() }
        indexed = nil
        scheduleSave()
        return added
    }

    /// The most recently visited pages, newest first; filtered by `query` if given.
    func recent(matching query: String = "", limit: Int = 300) -> [HistoryEntry] {
        let query = query.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty { return search(query, limit: limit).sorted { $0.lastVisit > $1.lastVisit } }
        return Array(entries.values.sorted { $0.lastVisit > $1.lastVisit }.prefix(limit))
    }

    func remove(_ url: URL) {
        guard entries.removeValue(forKey: url) != nil else { return }
        reindex(url)
        scheduleSave()
    }

    /// Forgets pages visited since `date` (all of them for nil).
    func clear(since date: Date?) {
        if let date {
            entries = entries.filter { $0.value.lastVisit < date }
        } else {
            cleared = true
            entries = [:]
        }
        indexed = nil
        scheduleSave()
    }

    func updateTitle(_ url: URL, _ title: String) {
        guard !title.isEmpty, let key = Self.key(url), var entry = entries[key], entry.title != title else { return }
        entry.title = title
        entries[key] = entry
        reindex(key)
        // Titles tick on some sites: a new title alone waits for the next save.
    }

    func search(_ query: String, limit: Int) -> [HistoryEntry] {
        let now = Date.now
        let wanted = Fuzzy.bytes(query)
        // The best `limit`, kept as it goes rather than sorting every match.
        var best: [(entry: HistoryEntry, score: Double)] = []
        best.reserveCapacity(limit + 1)
        for known in index.values {
            let match = max(Fuzzy.score(query: wanted, text: known.title), Fuzzy.score(query: wanted, text: known.display))
            guard match > 0 else { continue }
            let entry = known.entry
            let days = now.timeIntervalSince(entry.lastVisit) / 86_400
            let score = match * 3 + log2(Double(entry.visits) + 1) * 2 + max(0, 6 - days / 5)
            if best.count == limit, let last = best.last, score <= last.score { continue }
            let at = best.firstIndex { $0.score < score } ?? best.count
            best.insert((entry, score), at: at)
            if best.count > limit { best.removeLast() }
        }
        return best.map(\.entry)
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
        indexed = nil
    }

    private func scheduleSave() {
        guard saveTask == nil, persistent else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            // Saved already (saveNow), meanwhile.
            guard !Task.isCancelled, let self else { return }
            self.saveTask = nil
            guard self.persistent else { return }
            Store.save(Array(self.entries.values), to: Store.historyURL(self.profileID))
        }
    }

    /// Saves now, as Hop quits (and in tests).
    func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        guard persistent else { return }
        Store.saveNow(Array(entries.values), to: Store.historyURL(profileID))
    }
}
