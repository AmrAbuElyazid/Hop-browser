import Foundation

/// Where Hop keeps things: ~/Library/Application Support/Hop for what matters,
/// ~/Library/Caches for what can be fetched again.
enum Store {
    /// Where your data lives in a normal run.
    static let realFolder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Hop", isDirectory: true)

    static let folder: URL = {
        var base = realFolder
        #if DEBUG
        // Test runs keep their state somewhere else, never in your real folder.
        if let other = ProcessInfo.processInfo.environment["HOP_DATA_DIR"] {
            base = URL(fileURLWithPath: other, isDirectory: true)
        }
        #endif
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }()

    static let caches: URL = {
        var base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "sh.amr.hop", isDirectory: true)
        #if DEBUG
        // Test runs (unit tests have no bundle id of Hop's) keep theirs with their data.
        if let other = ProcessInfo.processInfo.environment["HOP_DATA_DIR"] {
            base = URL(fileURLWithPath: other, isDirectory: true).appendingPathComponent("Caches", isDirectory: true)
        }
        #endif
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }()

    /// Downloads: yours, or a test run's own beside its data.
    static var downloads: URL {
        let yours = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        guard isScratch else { return yours }
        let scratch = folder.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        return scratch
    }

    /// A test run's throwaway folder rather than yours: nothing should reach outside Hop.
    static var isScratch: Bool { folder != realFolder }

    static var stateURL: URL { folder.appendingPathComponent("state.json") }
    static var stateBackupURL: URL { folder.appendingPathComponent("state.backup.json") }
    static var statePreShrinkURL: URL { folder.appendingPathComponent("state.pre-shrink.json") }

    static func historyURL(_ profileID: UUID) -> URL {
        folder.appendingPathComponent("history-\(profileID.uuidString).json")
    }

    static func write(_ data: Data, to url: URL) {
        guard !Self.kept.contains(url) else {
            NSLog("Hop: not saving %@, which couldn't be read or set aside", url.lastPathComponent)
            return
        }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            NSLog("Hop: couldn't save %@: %@", url.lastPathComponent, error.localizedDescription)
        }
    }

    /// Writes raw bytes off the main thread on the serial saving queue.
    static func writeAsync(_ data: Data, to url: URL, after: (@Sendable () -> Void)? = nil) {
        let kept = Self.kept.contains(url)
        saving.async {
            guard !kept else { return }
            do {
                try data.write(to: url, options: .atomic)
                after?()
            } catch {
                NSLog("Hop: couldn't save %@: %@", url.lastPathComponent, error.localizedDescription)
            }
        }
    }

    /// Saves, one after another, off the main thread: what's saved is taken
    /// on the main thread, and turned into a file here.
    nonisolated private static let saving = DispatchQueue(label: "sh.amr.hop.saving", qos: .utility)

    /// Saves `value` to `url` in the background, after any save before it.
    static func save<Value: Encodable & Sendable>(_ value: Value, to url: URL) {
        let kept = Self.kept.contains(url)
        saving.async { encodeAndWrite(value, to: url, kept: kept) }
    }

    /// Saves now, once any save before it is done: as Hop quits.
    static func saveNow<Value: Encodable & Sendable>(_ value: Value, to url: URL) {
        let kept = Self.kept.contains(url)
        saving.sync { encodeAndWrite(value, to: url, kept: kept) }
    }

    nonisolated private static func encodeAndWrite<Value: Encodable>(_ value: Value, to url: URL, kept: Bool) {
        guard !kept else {
            NSLog("Hop: not saving %@, which couldn't be read or set aside", url.lastPathComponent)
            return
        }
        do {
            let encoded = try JSONEncoder().encode(value)
            if url.lastPathComponent == "state.json" {
                rotateStateBackups(at: url, incomingSize: encoded.count)
            }
            try encoded.write(to: url, options: .atomic)
        } catch {
            NSLog("Hop: couldn't save %@: %@", url.lastPathComponent, error.localizedDescription)
        }
    }

    /// Keeps a rolling last-good backup (`state.backup.json`) before overwriting
    /// `state.json`, plus a `state.pre-shrink.json` copy if a save unexpectedly
    /// drops below half the previous size (when previous > 4 KB).
    nonisolated static func rotateStateBackups(at url: URL, incomingSize: Int) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path),
              let existing = try? Data(contentsOf: url), !existing.isEmpty else { return }
        let dir = url.deletingLastPathComponent()
        if existing.count > 4096, incomingSize * 2 < existing.count {
            let preShrink = dir.appendingPathComponent("state.pre-shrink.json")
            try? existing.write(to: preShrink, options: .atomic)
        }
        let backup = dir.appendingPathComponent("state.backup.json")
        try? existing.write(to: backup, options: .atomic)
    }

    /// Reads the rolling backup for `state.json`, if present.
    static func readBackup(for url: URL) -> Data? {
        let backup = url.deletingLastPathComponent().appendingPathComponent("state.backup.json")
        guard FileManager.default.fileExists(atPath: backup.path) else { return nil }
        return try? Data(contentsOf: backup)
    }

    /// Deletes a saved file, after any save of it still on its way.
    static func remove(_ url: URL) {
        saving.async { try? FileManager.default.removeItem(at: url) }
    }

    /// Files that couldn't be read or set aside: never written over.
    private static var kept: Set<URL> = []

    /// What a saved file holds: nothing yet (a first run), or its data. One
    /// that's there but can't be read (its permissions, a disk error) is
    /// set aside, or else kept from being saved over, rather than taken
    /// for a first run and replaced with nothing.
    static func read(_ url: URL) -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            return try Data(contentsOf: url)
        } catch {
            NSLog("Hop: couldn't read %@: %@", url.lastPathComponent, error.localizedDescription)
            setAside(url)
            return nil
        }
    }

    /// A file Hop can no longer read is moved aside, never overwritten.
    static func setAside(_ url: URL) {
        let stamp = ISO8601DateFormatter().string(from: .now).replacingOccurrences(of: ":", with: "-")
        let aside = url.deletingPathExtension().appendingPathExtension("unreadable-\(stamp).json")
        do {
            try FileManager.default.moveItem(at: url, to: aside)
        } catch {
            NSLog("Hop: couldn't set %@ aside: %@", url.lastPathComponent, error.localizedDescription)
            kept.insert(url)
        }
    }
}
