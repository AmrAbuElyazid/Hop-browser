import Foundation

/// A folder in the temporary folder that belongs to this run of Hop, by its
/// process ID. Emptied as Hop quits; one a crash left behind goes at the
/// next launch.
struct ProcessFolder {
    let prefix: String

    var url: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(prefix + "\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: url)
    }

    /// Removes folders left by earlier Hop processes that have gone.
    func cleanUpStale() {
        let tmp = FileManager.default.temporaryDirectory
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard let entries = try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) else { return }
        for entry in entries {
            let name = entry.lastPathComponent
            guard name.hasPrefix(prefix), let pid = pid_t(name.dropFirst(prefix.count)), pid != ownPID else { continue }
            if kill(pid, 0) != 0 && errno == ESRCH {
                try? FileManager.default.removeItem(at: entry)
            }
        }
    }
}
