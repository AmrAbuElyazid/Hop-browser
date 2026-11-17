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
    private var saveTask: Task<Void, Never>?
    private static let limit = 20_000

    /// False for a private window's: kept in memory only, never read or written.
    let persistent: Bool

    init(profileID: UUID, persistent: Bool = true) {
        self.profileID = profileID
        self.persistent = persistent
        guard persistent, let data = try? Data(contentsOf: Store.historyURL(profileID)) else { return }
        guard let list = try? JSONDecoder().decode([HistoryEntry].self, from: data) else {
            Store.setAside(Store.historyURL(profileID))
            return
        }
        entries = Dictionary(list.map { ($0.url, $0) }) { a, b in a.lastVisit > b.lastVisit ? a : b }
    }

    func record(_ url: URL, title: String) {
        guard let key = Self.key(url) else { return }
        var entry = entries[key] ?? HistoryEntry(url: key, title: "", lastVisit: .now, visits: 0)
        entry.visits += 1
        entry.lastVisit = .now
        if !title.isEmpty { entry.title = title }
        entries[key] = entry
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
        scheduleSave()
    }

    /// Forgets pages visited since `date` (all of them for nil).
    func clear(since date: Date?) {
        if let date { entries = entries.filter { $0.value.lastVisit < date } } else { entries = [:] }
        scheduleSave()
    }

    func updateTitle(_ url: URL, _ title: String) {
        guard !title.isEmpty, let key = Self.key(url), var entry = entries[key], entry.title != title else { return }
        entry.title = title
        entries[key] = entry
        scheduleSave()
    }

    func search(_ query: String, limit: Int) -> [HistoryEntry] {
        let now = Date.now
        let scored = entries.values.compactMap { entry -> (HistoryEntry, Double)? in
            let match = max(Fuzzy.score(query, entry.title), Fuzzy.score(query, URLInput.display(entry.url)))
            guard match > 0 else { return nil }
            let days = now.timeIntervalSince(entry.lastVisit) / 86_400
            let frecency = log2(Double(entry.visits) + 1) * 2 + max(0, 6 - days / 5)
            return (entry, match * 3 + frecency)
        }
        return scored.sorted { $0.1 > $1.1 }.prefix(limit).map { $0.0 }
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
        for entry in entries.values {
            let candidate: String
            let url: URL
            if wantsPath {
                candidate = URLInput.display(entry.url)
                url = entry.url
            } else {
                var site = URLComponents()
                site.scheme = entry.url.scheme
                site.host = entry.url.host()
                site.port = entry.url.port
                site.path = "/"
                guard let siteURL = site.url else { continue }
                candidate = URLInput.display(siteURL)
                url = siteURL
            }
            guard candidate.lowercased().hasPrefix(prefix) else { continue }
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
    }

    private func scheduleSave() {
        guard saveTask == nil, persistent else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            self?.saveTask = nil
            self?.saveNow()
        }
    }

    func saveNow() {
        guard persistent, let data = try? JSONEncoder().encode(Array(entries.values)) else { return }
        Store.write(data, to: Store.historyURL(profileID))
    }
}
