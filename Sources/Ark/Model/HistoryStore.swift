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

    init(profileID: UUID) {
        self.profileID = profileID
        guard let data = try? Data(contentsOf: Store.historyURL(profileID)) else { return }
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

    /// The form an address is remembered in: http(s) only, no fragment, no password.
    static func key(_ url: URL) -> URL? {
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
        guard saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            self?.saveTask = nil
            self?.saveNow()
        }
    }

    func saveNow() {
        guard let data = try? JSONEncoder().encode(Array(entries.values)) else { return }
        Store.write(data, to: Store.historyURL(profileID))
    }
}
