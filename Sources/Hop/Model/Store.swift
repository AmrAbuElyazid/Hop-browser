import Foundation

/// Where Hop keeps things: ~/Library/Application Support/Hop for what matters,
/// ~/Library/Caches for what can be fetched again.
enum Store {
    /// Where your data lives in a normal run.
    static let realFolder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Hop", isDirectory: true)

    #if DEBUG
    /// Fallback throwaway directory when running inside a test runner before
    /// `Scratch.folder` sets `HOP_DATA_DIR`, so filtered unit tests can never
    /// read or write the developer's real Hop data or caches.
    private static let testRunnerFallback: URL? = {
        let env = ProcessInfo.processInfo.environment
        let name = ProcessInfo.processInfo.processName
        let isTestRunner = env["XCTestBundlePath"] != nil
            || env["XCTestConfigurationFilePath"] != nil
            || Bundle.main.bundleURL.pathExtension == "xctest"
            || name.contains("testing-helper")
            || name == "xctest"
        guard isTestRunner else { return nil }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("hop-tests-auto-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    }()
    #endif

    static let folder: URL = {
        var base = realFolder
        #if DEBUG
        // Test runs keep their state somewhere else, never in your real folder.
        if let other = ProcessInfo.processInfo.environment["HOP_DATA_DIR"], !other.isEmpty {
            base = URL(fileURLWithPath: other, isDirectory: true)
        } else if let fallback = testRunnerFallback {
            base = fallback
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
        if let other = ProcessInfo.processInfo.environment["HOP_DATA_DIR"], !other.isEmpty {
            base = URL(fileURLWithPath: other, isDirectory: true).appendingPathComponent("Caches", isDirectory: true)
        } else if let fallback = testRunnerFallback {
            base = fallback.appendingPathComponent("Caches", isDirectory: true)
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

    #if DEBUG
    /// Drains any pending async saves so test resets don't race with an earlier test's write.
    static func flushSavesForTests() {
        saving.sync {}
    }
    #endif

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
    /// `state.json` using an O(1) hard link (falling back to copy only if
    /// hard-linking isn't supported), plus a `state.pre-shrink.json` snapshot if
    /// a save unexpectedly drops below half the previous size (previous > 4 KB).
    /// Pre-shrink snapshots older than 7 days are automatically aged out.
    nonisolated static func rotateStateBackups(at url: URL, incomingSize: Int, now: Date = .now) {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let existingSize = (attrs[.size] as? NSNumber)?.intValue, existingSize > 0 else { return }
        let dir = url.deletingLastPathComponent()
        let preShrink = dir.appendingPathComponent("state.pre-shrink.json")
        if existingSize > 4096, incomingSize * 2 < existingSize {
            linkOrCopy(from: url, to: preShrink, fm: fm)
            try? fm.setAttributes([.modificationDate: now], ofItemAtPath: preShrink.path)
        } else if let preAttrs = try? fm.attributesOfItem(atPath: preShrink.path),
                  let modified = preAttrs[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) > 7 * 24 * 3600 {
            try? fm.removeItem(at: preShrink)
        }
        let backup = dir.appendingPathComponent("state.backup.json")
        linkOrCopy(from: url, to: backup, fm: fm)
    }

    nonisolated private static func linkOrCopy(from source: URL, to destination: URL, fm: FileManager) {
        let dir = destination.deletingLastPathComponent()
        let staging = dir.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try fm.linkItem(at: source, to: staging)
        } catch {
            do {
                try fm.copyItem(at: source, to: staging)
            } catch {
                try? fm.removeItem(at: staging)
                return
            }
        }
        if rename(staging.path, destination.path) != 0 {
            try? fm.removeItem(at: staging)
        }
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

    #if DEBUG
    static func isKeptForTests(_ url: URL) -> Bool { kept.contains(url) }
    static func clearKeptForTests(_ url: URL) { kept.remove(url) }
    #endif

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
