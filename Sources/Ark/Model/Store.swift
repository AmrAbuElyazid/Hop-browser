import Foundation

/// Where Ark keeps things: ~/Library/Application Support/Ark for what matters,
/// ~/Library/Caches for what can be fetched again.
enum Store {
    /// Where your data lives in a normal run.
    static let realFolder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Ark", isDirectory: true)

    static let folder: URL = {
        var base = realFolder
        #if DEBUG
        // Test runs keep their state somewhere else, never in your real folder.
        if let other = ProcessInfo.processInfo.environment["ARK_DATA_DIR"] {
            base = URL(fileURLWithPath: other, isDirectory: true)
        }
        #endif
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }()

    static let caches: URL = {
        var base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.amrabuelyazid.ark", isDirectory: true)
        #if DEBUG
        // Test runs (unit tests have no bundle id of Ark's) keep theirs with their data.
        if let other = ProcessInfo.processInfo.environment["ARK_DATA_DIR"] {
            base = URL(fileURLWithPath: other, isDirectory: true).appendingPathComponent("Caches", isDirectory: true)
        }
        #endif
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }()

    static var stateURL: URL { folder.appendingPathComponent("state.json") }

    static func historyURL(_ profileID: UUID) -> URL {
        folder.appendingPathComponent("history-\(profileID.uuidString).json")
    }

    static func write(_ data: Data, to url: URL) {
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            NSLog("Ark: couldn't save %@: %@", url.lastPathComponent, error.localizedDescription)
        }
    }

    /// A file Ark can no longer read is moved aside, never overwritten.
    static func setAside(_ url: URL) {
        let stamp = ISO8601DateFormatter().string(from: .now).replacingOccurrences(of: ":", with: "-")
        let aside = url.deletingPathExtension().appendingPathExtension("unreadable-\(stamp).json")
        try? FileManager.default.moveItem(at: url, to: aside)
    }
}
