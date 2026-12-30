// Adapted from Search (https://github.com/driceroland/Search), SessionCookies.swift.
// Copyright (c) 2026 Office Commun. MIT License; see THIRD_PARTY_NOTICES.md.

import AppKit
import Foundation
import WebKit

/// Serializable representation of a non-partitioned session cookie.
nonisolated struct SavedCookie: Codable, Equatable, Sendable {
    var name: String
    var value: String
    var domain: String
    var path: String
    var secure: Bool
    var httpOnly: Bool
    var sameSite: String?

    init?(_ cookie: HTTPCookie) {
        guard cookie.isSessionOnly, cookie.expiresDate == nil,
              cookie.properties?[HTTPCookiePropertyKey("StoragePartition")] == nil,
              cookie.properties?[HTTPCookiePropertyKey("Partitioned")] == nil,
              !cookie.name.isEmpty else { return nil }
        name = cookie.name
        value = cookie.value
        domain = cookie.domain
        path = cookie.path
        secure = cookie.isSecure
        httpOnly = cookie.isHTTPOnly
        sameSite = cookie.sameSitePolicy?.rawValue
    }

    var cookie: HTTPCookie? {
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name, .value: value, .domain: domain, .path: path.isEmpty ? "/" : path,
        ]
        if secure { properties[.secure] = "TRUE" }
        if httpOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        if let sameSite { properties[.sameSitePolicy] = sameSite }
        return HTTPCookie(properties: properties)
    }
}

nonisolated struct SavedCookies: Codable, Equatable, Sendable {
    var saved: Date
    var cookies: [SavedCookie]

    /// Session cookies older than 2 weeks are discarded as stale.
    static let keepFor: TimeInterval = 14 * 24 * 3600

    static func keeping(_ all: [HTTPCookie], at date: Date = .now) -> SavedCookies {
        let mine = all.compactMap(SavedCookie.init)
            .sorted { ($0.domain, $0.path, $0.name) < ($1.domain, $1.path, $1.name) }
        return SavedCookies(saved: date, cookies: mine)
    }

    func fresh(at date: Date = .now) -> [HTTPCookie] {
        let age = date.timeIntervalSince(saved)
        guard age >= -60, age <= Self.keepFor else { return [] }
        return cookies.compactMap(\.cookie)
    }

    func same(as other: SavedCookies) -> Bool { cookies == other.cookies }

    /// Returns only cookies from `back` that won't collide with any cookie
    /// already present in the jar (same name with overlapping domain & path),
    /// preventing stale session cookies from clobbering rotated auth tokens
    /// (e.g. Google's `SIDCC`, `__Secure-1PSIDTS`).
    static func missing(_ back: [HTTPCookie], from present: [HTTPCookie]) -> [HTTPCookie] {
        let there = Dictionary(grouping: present, by: \.name)
        return back.filter { cookie in
            !(there[cookie.name] ?? []).contains { sentTogether($0, cookie) }
        }
    }

    static func sentTogether(_ a: HTTPCookie, _ b: HTTPCookie) -> Bool {
        func host(_ c: HTTPCookie) -> String {
            let d = c.domain.lowercased()
            return d.hasPrefix(".") ? String(d.dropFirst()) : d
        }
        func folder(_ c: HTTPCookie) -> String { c.path.hasSuffix("/") ? c.path : c.path + "/" }
        let (ha, hb) = (host(a), host(b))
        let domains = ha == hb || ha.hasSuffix("." + hb) || hb.hasSuffix("." + ha)
        let (pa, pb) = (folder(a), folder(b))
        return domains && (pa.hasPrefix(pb) || pb.hasPrefix(pa))
    }
}

/// Persists non-partitioned session cookies per persistent profile store across
/// quit/relaunch and network-process restarts. Never runs for private windows or
/// non-persistent stores; files are written `0o600` and excluded from backups.
@MainActor
final class SessionCookies: NSObject, WKHTTPCookieStoreObserver {
    static let shared = SessionCookies()

    nonisolated static let restoreWait: TimeInterval = 1.0
    private static let quietDelay: Duration = .milliseconds(400)
    private static let pollWindow: TimeInterval = 60
    private static let pollInterval: TimeInterval = 5

    private var watched: [String: WKWebsiteDataStore] = [:]
    private var waiting: [String: Task<Void, Never>] = [:]
    /// Changed since the last read.
    private var unsaved: Set<String> = []
    private var written: [String: SavedCookies] = [:]
    private var pollUntil: [String: Date] = [:]
    private var polling: Task<Void, Never>?
    private var generation: [String: Int] = [:]
    private var networkSeen: [String: Int32] = [:]
    private var restoringCount: [String: Int] = [:]
    private var restoreSince: [String: Date] = [:]
    private var afterRestore: [String: [@MainActor () -> Void]] = [:]

    private static func key(_ store: WKWebsiteDataStore) -> String {
        store.identifier?.uuidString.lowercased() ?? "default"
    }

    static func file(_ key: String) -> URL {
        Store.folder.appendingPathComponent("session-cookies-\(key).json")
    }

    static func keep(_ store: WKWebsiteDataStore) {
        guard store.isPersistent else { return }
        shared.watch(store)
    }

    static func activity(in store: WKWebsiteDataStore) {
        guard store.isPersistent else { return }
        shared.arm(Self.key(store))
    }

    static func pageFinished(in store: WKWebsiteDataStore) {
        guard store.isPersistent else { return }
        let key = Self.key(store)
        shared.changed(key)
        shared.arm(key)
    }

    static func beforeLoad(in store: WKWebsiteDataStore, _ go: @escaping @MainActor () -> Void) {
        guard store.isPersistent else { return go() }
        let key = Self.key(store)
        shared.bringBackIfRestarted(key)
        shared.whenRestored(key, go)
    }

    static func forget(profileID: UUID) {
        shared.drop(profileID.uuidString.lowercased(), erased: true)
    }

    static func forgetSite(_ host: String, in store: WKWebsiteDataStore) {
        guard store.isPersistent else { return }
        let key = Self.key(store)
        shared.changed(key)
    }

    /// Snapshots all watched stores and asks WebKit to flush its own persistent
    /// cookies to disk on quit (best effort within a tight deadline, exiting as
    /// soon as all stores finish).
    static func flushOnQuit() {
        let stores = Array(shared.watched)
        guard !stores.isEmpty else { return }
        var remaining = stores.count
        for (key, store) in stores {
            shared.waiting[key]?.cancel()
            shared.waiting[key] = nil
            Task { @MainActor in
                defer { remaining -= 1 }
                await shared.save(key)
                await Self.flushToDisk(store.httpCookieStore)
            }
        }
        // Pump the main runloop briefly (up to 400ms) until all XPC replies land.
        let deadline = Date.now.addingTimeInterval(0.4)
        while remaining > 0, Date.now < deadline {
            if !RunLoop.main.run(mode: .default, before: Date.now.addingTimeInterval(0.01)) { break }
        }
    }

    func watch(_ store: WKWebsiteDataStore) {
        let key = Self.key(store)
        guard watched[key] == nil else { return }
        watched[key] = store
        Self.clearLeftovers(key)
        let saved = Self.read(key)
        if let saved { written[key] = saved }
        let back = saved?.fresh() ?? []
        if !back.isEmpty {
            let asked = generation[key, default: 0]
            beginRestore(key)
            Task { @MainActor [weak self] in await self?.bringBack(key, back, asked: asked) }
        } else if saved != nil {
            Self.remove(key)
            written[key] = nil
        }
        store.httpCookieStore.add(self)
    }

    func drop(_ key: String, erased: Bool = false) {
        if erased, let store = watched.removeValue(forKey: key) {
            store.httpCookieStore.remove(self)
        }
        waiting[key]?.cancel()
        waiting[key] = nil
        unsaved.remove(key)
        written[key] = nil
        pollUntil[key] = nil
        generation[key, default: 0] += 1
        Self.remove(key)
    }

    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        MainActor.assumeIsolated {
            guard let key = watched.first(where: { $0.value.httpCookieStore === cookieStore })?.key else { return }
            changed(key)
        }
    }

    func changed(_ key: String) {
        guard watched[key] != nil else { return }
        unsaved.insert(key)
        waiting[key]?.cancel()
        waiting[key] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.quietDelay)
            guard !Task.isCancelled else { return }
            await self?.save(key)
        }
    }

    func arm(_ key: String) {
        guard watched[key] != nil else { return }
        let deadline = Date.now.addingTimeInterval(Self.pollWindow)
        pollUntil[key] = max(pollUntil[key] ?? .distantPast, deadline)
        guard polling == nil else { return }
        polling = Task { @MainActor [weak self] in
            while let self {
                try? await Task.sleep(for: .seconds(Self.pollInterval))
                guard !Task.isCancelled else { return }
                await self.poll()
                if self.pollUntil.isEmpty { self.polling = nil; return }
            }
        }
    }

    /// What the observer can't say: that the network process restarted. A
    /// store's cookies are read only if they changed and haven't stopped
    /// changing for long enough to be saved.
    func poll() async {
        let now = Date.now
        pollUntil = pollUntil.filter { $0.value > now }
        for key in pollUntil.keys.sorted() {
            if unsaved.contains(key) {
                waiting[key]?.cancel()
                await save(key)
            } else if (restoringCount[key] ?? 0) == 0 {
                bringBackIfRestarted(key)
            }
        }
    }

    private func save(_ key: String) async {
        guard let store = watched[key] else { return }
        unsaved.remove(key)
        let asked = generation[key, default: 0]
        let all = await store.httpCookieStore.allCookies()
        guard !Task.isCancelled, generation[key, default: 0] == asked else { return }
        if (restoringCount[key] ?? 0) > 0 { return }
        if bringBackIfRestarted(key) { return }
        let now = SavedCookies.keeping(all)
        if let before = written[key], before.same(as: now) { return }
        if now.cookies.isEmpty {
            Self.remove(key)
            written[key] = now
            return
        }
        if Self.write(now, to: Self.file(key)) {
            written[key] = now
        } else {
            unsaved.insert(key)
        }
    }

    /// Whether the network process restarted, taking the session cookies with
    /// it. They're put back, and what the new one has is read once.
    @discardableResult
    private func bringBackIfRestarted(_ key: String) -> Bool {
        guard restarted(key) else { return false }
        guard let back = written[key]?.fresh(), !back.isEmpty else {
            changed(key)
            return true
        }
        let asked = generation[key, default: 0]
        beginRestore(key)
        Task { @MainActor [weak self] in await self?.bringBack(key, back, asked: asked) }
        return true
    }

    private func beginRestore(_ key: String) {
        if (restoringCount[key] ?? 0) == 0 { restoreSince[key] = .now }
        restoringCount[key, default: 0] += 1
    }

    private func whenRestored(_ key: String, _ go: @escaping @MainActor () -> Void) {
        guard (restoringCount[key] ?? 0) > 0 else { return go() }
        let since = restoreSince[key] ?? .now
        let left = min(max(since.addingTimeInterval(Self.restoreWait).timeIntervalSinceNow, 0), Self.restoreWait)
        guard left > 0 else { return go() }
        var gone = false
        let once: @MainActor () -> Void = {
            guard !gone else { return }
            gone = true
            go()
        }
        afterRestore[key, default: []].append(once)
        DispatchQueue.main.asyncAfter(deadline: .now() + left) { MainActor.assumeIsolated { once() } }
    }

    private func endRestore(_ key: String) {
        guard let n = restoringCount[key] else { return }
        restoringCount[key] = n > 1 ? n - 1 : nil
        guard restoringCount[key] == nil else { return }
        restoreSince[key] = nil
        afterRestore.removeValue(forKey: key)?.forEach { $0() }
        // Nothing is saved during a restore, so what changed meanwhile is now.
        changed(key)
    }

    private func bringBack(_ key: String, _ back: [HTTPCookie], asked: Int) async {
        defer { endRestore(key) }
        guard let store = watched[key] else { return }
        let jar = store.httpCookieStore
        let still = { [weak self] in self?.generation[key, default: 0] == asked && self?.watched[key] === store }
        guard still() else { return }
        let all = await jar.allCookies()
        guard still() else { return }
        // The process being filled: if it goes too, the save after this sees it.
        _ = restarted(key)
        let missing = SavedCookies.missing(back, from: all)
        await withTaskGroup(of: Void.self) { group in
            for cookie in missing {
                group.addTask { @MainActor in
                    guard still() else { return }
                    await jar.setCookie(cookie)
                }
            }
        }
    }

    private func restarted(_ key: String) -> Bool {
        guard let store = watched[key] else { return false }
        let now = Self.networkProcess(of: store)
        let before = networkSeen[key] ?? 0
        if now != 0 { networkSeen[key] = now }
        guard now != before else { return false }
        // WebKit tells an observer nothing about a new process's cookies until
        // it's added again. The first one seen may not be the first there was.
        store.httpCookieStore.remove(self)
        store.httpCookieStore.add(self)
        return before != 0
    }

    nonisolated static func networkProcess(of store: WKWebsiteDataStore) -> Int32 {
        let ask = NSSelectorFromString("_networkProcessIdentifier")
        guard store.responds(to: ask) else { return 0 }
        typealias Get = @convention(c) (AnyObject, Selector) -> Int32
        return unsafeBitCast(store.method(for: ask), to: Get.self)(store, ask)
    }

    static func flushToDisk(_ jar: WKHTTPCookieStore) async {
        let flush = NSSelectorFromString("_flushCookiesToDiskWithCompletionHandler:")
        guard jar.responds(to: flush) else { return }
        typealias Flush = @convention(c) (AnyObject, Selector, @escaping @convention(block) () -> Void) -> Void
        let call = unsafeBitCast(jar.method(for: flush), to: Flush.self)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            call(jar, flush) { done.resume() }
        }
    }

    // MARK: - File I/O

    private static func read(_ key: String) -> SavedCookies? {
        guard let data = try? Data(contentsOf: file(key)) else { return nil }
        return try? JSONDecoder().decode(SavedCookies.self, from: data)
    }

    private static func remove(_ key: String) {
        try? FileManager.default.removeItem(at: file(key))
        clearLeftovers(key)
    }

    private static func clearLeftovers(_ key: String) {
        let target = file(key)
        let folder = target.deletingLastPathComponent()
        let prefix = ".\(target.lastPathComponent)."
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where name.hasPrefix(prefix) && name.hasSuffix(".writing") {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    @discardableResult
    nonisolated static func write(_ saved: SavedCookies, to target: URL) -> Bool {
        guard let data = try? JSONEncoder().encode(saved) else { return false }
        let folder = target.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let aside = folder.appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString).writing")
        guard FileManager.default.createFile(atPath: aside.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            try? FileManager.default.removeItem(at: aside)
            return false
        }
        var url = aside
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        guard rename(aside.path, target.path) == 0 else {
            try? FileManager.default.removeItem(at: aside)
            return false
        }
        return true
    }
}
