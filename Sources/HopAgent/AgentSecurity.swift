import Darwin
import Foundation

/// Session and path conventions for HopAgent Unix domain sockets.
public nonisolated enum AgentPaths {
    /// macOS `sockaddr_un.sun_path` holds 104 bytes including the trailing NUL.
    public static let maxUnixSocketPathBytes = 103
    public static let maxSessionNameLength = 32

    /// Validates a session name so it cannot escape the socket directory or exceed `sun_path`.
    public static func isValidSessionName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= maxSessionNameLength else { return false }
        let scalars = Array(name.unicodeScalars)
        guard let first = scalars.first,
              (first >= "a" && first <= "z") || (first >= "A" && first <= "Z") || (first >= "0" && first <= "9") else {
            return false
        }
        return scalars.allSatisfy { s in
            (s >= "a" && s <= "z") || (s >= "A" && s <= "Z") || (s >= "0" && s <= "9")
                || s == "-" || s == "_" || s == "."
        }
    }

    /// Directory for headless agent session sockets (`~/Library/Caches/sh.amr.hop/agent` by default).
    /// Using the per-user Caches folder (0700) instead of world-writable `/tmp` prevents
    /// symlink/squatting attacks by other local users while staying well under 104 bytes.
    public static func defaultSessionsDirectory() -> URL {
        if let override = ProcessInfo.processInfo.environment["HOP_AGENT_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches
            .appendingPathComponent("sh.amr.hop", isDirectory: true)
            .appendingPathComponent("agent", isDirectory: true)
    }

    /// Ensures the socket directory exists, is not a symlink, is owned by this user, and has mode `0700`.
    /// Never silently `chmod`s an arbitrary pre-existing directory (such as `$HOME`): only tightens
    /// permissions on directories it creates itself or on the dedicated default sessions directory.
    public static func ensureSecureDirectory(_ dir: URL) throws {
        let fm = FileManager.default
        let path = dir.path
        let defaultDirPath = defaultSessionsDirectory().standardizedFileURL.path
        let isDedicatedDefault = dir.standardizedFileURL.path == defaultDirPath

        var st = stat()
        if lstat(path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                throw AgentError.policyBlocked("Agent socket directory \(path) exists and is not a real directory")
            }
            guard st.st_uid == getuid() else {
                throw AgentError.policyBlocked("Agent socket directory \(path) is not owned by current user")
            }
            let mode = st.st_mode & 0o777
            if mode != 0o700 {
                if isDedicatedDefault {
                    guard chmod(path, 0o700) == 0 else {
                        throw AgentError.policyBlocked("Failed to tighten permissions on \(path) to 0700")
                    }
                } else {
                    throw AgentError.policyBlocked(
                        String(format: "Refusing to use directory %@ with mode %04o for agent socket; create a dedicated 0700 directory", path, mode)
                    )
                }
            }
            return
        }

        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = chmod(path, 0o700)
        // Re-verify after creation.
        guard lstat(path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == getuid(),
              (st.st_mode & 0o777) == 0o700 else {
            throw AgentError.policyBlocked("Failed to verify secure 0700 socket directory \(path)")
        }
    }

    public static func socketURL(session: String, directory: URL? = nil) throws -> URL {
        guard isValidSessionName(session) else {
            throw AgentError.invalidParams("Invalid session name '\(session)': use 1–\(maxSessionNameLength) alphanumeric, '.', '-', or '_' characters starting with a letter or digit")
        }
        let dir = directory ?? defaultSessionsDirectory()
        let url = dir.appendingPathComponent("\(session).sock")
        try validateSocketPath(url.path)
        return url
    }

    public static func lockURL(for socketURL: URL) -> URL {
        URL(fileURLWithPath: socketURL.path + ".lock")
    }

    public static func spawnLockURL(for socketURL: URL) -> URL {
        URL(fileURLWithPath: socketURL.path + ".spawn.lock")
    }

    public static func validateSocketPath(_ path: String) throws {
        let bytes = path.utf8.count
        guard bytes > 0, bytes <= maxUnixSocketPathBytes else {
            throw AgentError.invalidParams("Unix socket path length \(bytes) exceeds macOS limit (\(maxUnixSocketPathBytes) bytes): \(path)")
        }
    }
}

// MARK: - URL Parsing

/// Parses user/agent URL inputs without mistaking `host:port` (like `localhost:3000`) for a URL scheme.
public nonisolated enum AgentURLParser {
    private static let nonAuthoritySchemes: Set<String> = [
        "about", "javascript", "mailto", "data", "tel", "blob", "urn",
    ]

    public static func parse(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AgentError.invalidParams("URL is empty")
        }

        // Local path syntax (`./foo.html`, `../foo.html`, `/abs/path`) maps to `file://`
        // so `AgentPolicy` enforces `--allow-file` instead of turning it into `https://./foo.html`.
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("./") || trimmed.hasPrefix("../") || trimmed == "~" || trimmed.hasPrefix("~/") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded).standardizedFileURL
        }

        // Explicit authority scheme (`scheme://...`)
        if let range = trimmed.range(of: "://") {
            let scheme = String(trimmed[..<range.lowerBound]).lowercased()
            if !scheme.isEmpty, scheme.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "." }) {
                guard let url = URL(string: trimmed) else {
                    throw AgentError.invalidParams("Invalid URL: \(raw)")
                }
                return url
            }
        }

        // Known non-`://` scheme (`about:blank`, `mailto:a@b`, `javascript:...`, `file:/...`)
        if let colon = trimmed.firstIndex(of: ":") {
            let prefix = String(trimmed[..<colon]).lowercased()
            if prefix == "file" || nonAuthoritySchemes.contains(prefix) {
                guard let url = URL(string: trimmed) else {
                    throw AgentError.invalidParams("Invalid URL: \(raw)")
                }
                return url
            }
        }

        // Bare host[:port][/path] — default local loopback hosts to http://, everything else to https://.
        let lower = trimmed.lowercased()
        let isLocal = lower == "localhost" || lower.hasPrefix("localhost:") || lower.hasPrefix("localhost/")
            || lower == "127.0.0.1" || lower.hasPrefix("127.0.0.1:") || lower.hasPrefix("127.0.0.1/")
            || lower == "[::1]" || lower.hasPrefix("[::1]:") || lower.hasPrefix("[::1]/")
        let defaultScheme = isLocal ? "http://" : "https://"
        guard let url = URL(string: defaultScheme + trimmed), let host = url.host, !host.isEmpty else {
            throw AgentError.invalidParams("Invalid URL: \(raw)")
        }
        return url
    }
}

// MARK: - Navigation & Capability Policy

/// Security policy enforced on every headless or live agent session.
/// Note: domain allow/deny rules govern main-frame, iframe, and popup navigations (not passive
/// subresources such as images or CSS).
public nonisolated struct AgentPolicy: Codable, Equatable, Sendable {
    /// Local directories allowed for `file://` navigation (empty = all `file://` URLs blocked).
    public var allowedFileRoots: [String]
    /// Local directories allowed for `<input type="file">` uploads. If empty, defaults to
    /// `allowedFileRoots` plus the current working directory and system temp directory.
    public var allowedUploadRoots: [String]
    /// If non-empty, only these hosts (or their subdomains) may be visited over http/https.
    public var allowedDomains: [String]
    /// Hosts (and their subdomains) that are always blocked.
    public var deniedDomains: [String]
    /// Whether arbitrary page JS evaluation (`eval`) is permitted.
    public var allowEval: Bool
    /// Maximum open tabs in a headless session.
    public var maxTabs: Int
    /// Maximum single RPC payload size in bytes.
    public var maxFrameBytes: Int
    /// Idle shutdown timeout in seconds (0 disables auto-exit).
    public var idleTimeoutSeconds: TimeInterval

    public init(
        allowedFileRoots: [String] = [],
        allowedUploadRoots: [String] = [],
        allowedDomains: [String] = [],
        deniedDomains: [String] = [],
        allowEval: Bool = true,
        maxTabs: Int = 20,
        maxFrameBytes: Int = 16 * 1024 * 1024,
        idleTimeoutSeconds: TimeInterval = 900
    ) {
        self.allowedFileRoots = allowedFileRoots
        self.allowedUploadRoots = allowedUploadRoots
        self.allowedDomains = allowedDomains.map { $0.lowercased() }
        self.deniedDomains = deniedDomains.map { $0.lowercased() }
        self.allowEval = allowEval
        self.maxTabs = max(1, min(100, maxTabs))
        self.maxFrameBytes = max(64 * 1024, min(64 * 1024 * 1024, maxFrameBytes))
        self.idleTimeoutSeconds = (idleTimeoutSeconds.isFinite && idleTimeoutSeconds >= 0) ? min(idleTimeoutSeconds, 86_400) : 900
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            allowedFileRoots: try c.decodeIfPresent([String].self, forKey: .allowedFileRoots) ?? [],
            allowedUploadRoots: try c.decodeIfPresent([String].self, forKey: .allowedUploadRoots) ?? [],
            allowedDomains: try c.decodeIfPresent([String].self, forKey: .allowedDomains) ?? [],
            deniedDomains: try c.decodeIfPresent([String].self, forKey: .deniedDomains) ?? [],
            allowEval: try c.decodeIfPresent(Bool.self, forKey: .allowEval) ?? true,
            maxTabs: try c.decodeIfPresent(Int.self, forKey: .maxTabs) ?? 20,
            maxFrameBytes: try c.decodeIfPresent(Int.self, forKey: .maxFrameBytes) ?? (16 * 1024 * 1024),
            idleTimeoutSeconds: try c.decodeIfPresent(TimeInterval.self, forKey: .idleTimeoutSeconds) ?? 900
        )
    }

    public static let headlessDefault = AgentPolicy()

    /// Validates whether the session is allowed to navigate to `url`.
    public func validateNavigation(_ url: URL) -> Result<Void, AgentError> {
        let scheme = (url.scheme ?? "").lowercased()
        switch scheme {
        case "about":
            if url.absoluteString.lowercased() == "about:blank" {
                return .success(())
            }
            return .failure(.policyBlocked("Navigation to '\(url.absoluteString)' is not allowed"))

        case "http", "https":
            guard let host = url.host?.lowercased(), !host.isEmpty else {
                return .failure(.invalidParams("URL has no host: \(url.absoluteString)"))
            }
            if deniedDomains.contains(where: { Self.hostMatches(host, rule: $0) }) {
                return .failure(.policyBlocked("Domain '\(host)' is blocked by policy"))
            }
            if !allowedDomains.isEmpty && !allowedDomains.contains(where: { Self.hostMatches(host, rule: $0) }) {
                return .failure(.policyBlocked("Domain '\(host)' is not in the allowed domain list"))
            }
            return .success(())

        case "file":
            guard !allowedFileRoots.isEmpty else {
                return .failure(.policyBlocked("file:// URLs are blocked by default (pass --allow-file <dir> to allow a specific folder)"))
            }
            let targetPath = Self.canonicalPath(url)
            let allowed = allowedFileRoots.contains { root in
                let rootPath = Self.canonicalPath(URL(fileURLWithPath: root, isDirectory: true))
                return Self.isPath(targetPath, insideRoot: rootPath)
            }
            if allowed {
                return .success(())
            }
            return .failure(.policyBlocked("File '\(targetPath)' is outside allowed --allow-file directories"))

        default:
            return .failure(.policyBlocked("URL scheme '\(scheme.isEmpty ? "<none>" : scheme)' is blocked by policy"))
        }
    }

    /// Validates a local file path for `<input type="file">` upload.
    /// Restricts uploads to configured upload/file roots (or cwd + temp dir by default) so a
    /// prompt-injected page cannot coerce an agent into uploading sensitive dotfiles like `~/.ssh/id_rsa`.
    public func validateUploadFile(_ path: String, workingDirectory: String? = nil) -> Result<URL, AgentError> {
        guard !path.isEmpty else {
            return .failure(.invalidParams("Upload file path is empty"))
        }
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return .failure(.notFound("Upload file does not exist: \(path)"))
        }
        guard !isDir.boolValue else {
            return .failure(.invalidParams("Upload path is a directory, not a file: \(path)"))
        }
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            return .failure(.policyBlocked("Upload file is not readable: \(path)"))
        }

        let roots: [String]
        if !allowedUploadRoots.isEmpty {
            roots = allowedUploadRoots + allowedFileRoots
        } else {
            let cwd = workingDirectory ?? FileManager.default.currentDirectoryPath
            let canonicalCWD = Self.canonicalPath(URL(fileURLWithPath: cwd, isDirectory: true))
            let canonicalHome = Self.canonicalPath(FileManager.default.homeDirectoryForCurrentUser)
            // Never implicitly allow `$HOME` or `/` (or ancestors of `$HOME`) as a default upload root,
            // preventing `~/.ssh/id_rsa` uploads when a daemon happened to start in `$HOME`.
            let cwdIsSafeDefault = canonicalCWD != "/" && !Self.isPath(canonicalHome, insideRoot: canonicalCWD)
            let tmp = FileManager.default.temporaryDirectory.path
            roots = allowedFileRoots + (cwdIsSafeDefault ? [cwd] : []) + [tmp, "/tmp"]
        }

        let targetPath = url.path
        let inAllowedRoot = roots.contains { root in
            let rootPath = Self.canonicalPath(URL(fileURLWithPath: root, isDirectory: true))
            return Self.isPath(targetPath, insideRoot: rootPath)
        }
        guard inAllowedRoot else {
            return .failure(.policyBlocked("Upload file '\(targetPath)' is outside allowed upload directories (pass --allow-file <dir>)"))
        }
        return .success(url)
    }

    public static func hostMatches(_ host: String, rule: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        var r = rule.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if r.hasPrefix("*.") { r = String(r.dropFirst(2)) }
        guard !h.isEmpty, !r.isEmpty else { return false }
        return h == r || h.hasSuffix("." + r)
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func isPath(_ candidate: String, insideRoot root: String) -> Bool {
        if root == "/" { return candidate.hasPrefix("/") }
        let normalizedRoot = root.hasSuffix("/") ? String(root.dropLast()) : root
        return candidate == normalizedRoot || candidate.hasPrefix(normalizedRoot + "/")
    }
}

// MARK: - Peer Verification (macOS LOCAL_PEERCRED / LOCAL_PEERPID)

public nonisolated struct PeerIdentity: Equatable, Sendable {
    public let uid: uid_t
    public let pid: pid_t?
    public let executablePath: String?

    public init(uid: uid_t, pid: pid_t?, executablePath: String?) {
        self.uid = uid
        self.pid = pid
        self.executablePath = executablePath
    }

    /// Reads kernel-verified peer UID and PID from an accepted Unix domain socket fd.
    public static func inspect(fd: Int32) -> PeerIdentity? {
        var cred = xucred()
        var credLen = socklen_t(MemoryLayout<xucred>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &cred, &credLen) == 0 else {
            return nil
        }

        var pid: pid_t = 0
        var pidLen = socklen_t(MemoryLayout<pid_t>.size)
        let resolvedPID: pid_t? = (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &pidLen) == 0 && pid > 0) ? pid : nil

        var execPath: String?
        if let p = resolvedPID {
            var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
            let len = proc_pidpath(p, &buf, UInt32(buf.count))
            if len > 0 {
                execPath = String(cString: buf)
            }
        }
        return PeerIdentity(uid: cred.cr_uid, pid: resolvedPID, executablePath: execPath)
    }
}

// MARK: - Advisory File Lock

// In Swift's Darwin module, `struct flock` shadows the BSD `flock(2)` function; bind it directly.
@_silgen_name("flock")
private nonisolated func bsdFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// Lightweight `flock` RAII wrapper used to serialize socket bind/cleanup and daemon auto-spawn.
/// Uses per-open-file-description `flock(2)` locks, which serialize both multi-process and
/// in-process callers cleanly.
public nonisolated final class AdvisoryFileLock {
    private var fd: Int32

    private init(fd: Int32) {
        self.fd = fd
    }

    deinit {
        unlock()
    }

    public static func acquire(at url: URL, nonBlocking: Bool = false) throws -> AdvisoryFileLock? {
        let fd = Darwin.open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw AgentError.internalError("Failed to open lock file \(url.path): \(String(cString: strerror(errno)))")
        }
        _ = fchmod(fd, 0o600)
        let op = nonBlocking ? (LOCK_EX | LOCK_NB) : LOCK_EX
        while true {
            if bsdFlock(fd, op) == 0 {
                return AdvisoryFileLock(fd: fd)
            }
            if errno == EINTR { continue }
            if nonBlocking && (errno == EWOULDBLOCK || errno == EAGAIN) {
                Darwin.close(fd)
                return nil
            }
            let err = String(cString: strerror(errno))
            Darwin.close(fd)
            throw AgentError.internalError("flock(\(url.path)) failed: \(err)")
        }
    }

    public func unlock() {
        guard fd >= 0 else { return }
        _ = bsdFlock(fd, LOCK_UN)
        Darwin.close(fd)
        fd = -1
    }
}
