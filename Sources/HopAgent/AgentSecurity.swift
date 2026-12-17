import Darwin
import Foundation
import Security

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

    /// Default Unix socket path for live Hop.app attachment.
    /// Uses `HOP_LIVE_SOCKET` if set, else `<HOP_DATA_DIR>/agent/live.sock` in DEBUG builds,
    /// else `~/Library/Application Support/Hop/agent/live.sock` (matching `Store.folder`).
    public static func defaultLiveSocketURL() -> URL {
        if let override = ProcessInfo.processInfo.environment["HOP_LIVE_SOCKET"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        let base: URL
        #if DEBUG
        if let dataDir = ProcessInfo.processInfo.environment["HOP_DATA_DIR"], !dataDir.isEmpty {
            base = URL(fileURLWithPath: dataDir, isDirectory: true)
        } else {
            base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Hop", isDirectory: true)
        }
        #else
        base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hop", isDirectory: true)
        #endif
        return base
            .appendingPathComponent("agent", isDirectory: true)
            .appendingPathComponent("live.sock")
    }

    /// Ensures the socket directory exists, is not a symlink, is owned by this user, and has mode `0700`.
    /// Never silently `chmod`s an arbitrary pre-existing directory (such as `$HOME`): only tightens
    /// permissions on directories it creates itself or on Hop's dedicated default agent directories.
    public static func ensureSecureDirectory(_ dir: URL) throws {
        let fm = FileManager.default
        let path = dir.path
        let candidatePath = dir.standardizedFileURL.path
        let defaultDirPath = defaultSessionsDirectory().standardizedFileURL.path
        let defaultLiveDirPath = defaultLiveSocketURL().deletingLastPathComponent().standardizedFileURL.path
        let isDedicatedDefault = candidatePath == defaultDirPath || candidatePath == defaultLiveDirPath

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

    public static func liveDefault(
        allowEval: Bool = false,
        deniedDomains: [String] = [],
        allowedFileRoots: [String] = []
    ) -> AgentPolicy {
        AgentPolicy(
            allowedFileRoots: allowedFileRoots,
            allowedUploadRoots: allowedFileRoots,
            allowedDomains: [],
            deniedDomains: deniedDomains,
            allowEval: allowEval,
            maxTabs: 100,
            maxFrameBytes: 16 * 1024 * 1024,
            idleTimeoutSeconds: 0
        )
    }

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
    public func validateUploadFile(
        _ path: String,
        workingDirectory: String? = nil,
        allowWorkingDirectory: Bool = true,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Result<URL, AgentError> {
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
            let tmp = FileManager.default.temporaryDirectory.path
            var defaultRoots = allowedFileRoots + [tmp, "/tmp"]
            if allowWorkingDirectory {
                let cwd = workingDirectory ?? FileManager.default.currentDirectoryPath
                let canonicalCWD = Self.canonicalPath(URL(fileURLWithPath: cwd, isDirectory: true))
                let canonicalHome = Self.canonicalPath(homeDirectory)
                // Never implicitly allow `$HOME` or `/` (or ancestors of `$HOME`) as a default upload root,
                // preventing `~/.ssh/id_rsa` uploads when a daemon happened to start in `$HOME`.
                let cwdIsSafeDefault = canonicalCWD != "/" && !Self.isPath(canonicalHome, insideRoot: canonicalCWD)
                if cwdIsSafeDefault {
                    defaultRoots.append(cwd)
                }
            }
            roots = defaultRoots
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

    /// Validates an output file path for screenshots (`.png`) or exported PDFs (`.pdf`).
    /// Enforces extension matching, refuses symlinks and directories/special files, resolves
    /// ancestor symlinks before checking allowed roots, and optionally restricts writes to
    /// temporary directories with no overwrite (for read-only sessions) or to allowed output roots.
    public func validateOutputFile(
        _ rawPath: String,
        requiredExtension: String,
        restrictToAllowedRoots: Bool = false,
        restrictToTempNoOverwrite: Bool = false,
        workingDirectory: String? = nil,
        allowWorkingDirectory: Bool = true
    ) -> Result<URL, AgentError> {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.invalidParams("Output file path is empty"))
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        let expectedExt = requiredExtension.lowercased()
        guard url.pathExtension.lowercased() == expectedExt else {
            return .failure(.policyBlocked("Output path must end with '.\(expectedExt)'"))
        }

        // Reject symlinks or non-regular files at the raw target path first.
        var st = stat()
        if lstat(url.path, &st) == 0 {
            let kind = st.st_mode & S_IFMT
            if kind == S_IFLNK {
                return .failure(.policyBlocked("Refusing to write through symlink: \(url.path)"))
            }
            if kind != S_IFREG {
                return .failure(.policyBlocked("Output path exists and is not a regular file: \(url.path)"))
            }
            if restrictToTempNoOverwrite {
                return .failure(.policyBlocked("Read-only sessions cannot overwrite an existing file: \(url.path)"))
            }
        }

        let canonicalParentURL = Self.canonicalPathResolvingExistingAncestor(url.deletingLastPathComponent())
        let canonicalParent = canonicalParentURL.path
        let finalURL = canonicalParentURL.appendingPathComponent(url.lastPathComponent)

        // Re-check resolved target path in case an ancestor directory was a symlink.
        var finalSt = stat()
        if lstat(finalURL.path, &finalSt) == 0 {
            let kind = finalSt.st_mode & S_IFMT
            if kind == S_IFLNK {
                return .failure(.policyBlocked("Refusing to write through symlink: \(finalURL.path)"))
            }
            if kind != S_IFREG {
                return .failure(.policyBlocked("Output path exists and is not a regular file: \(finalURL.path)"))
            }
            if restrictToTempNoOverwrite {
                return .failure(.policyBlocked("Read-only sessions cannot overwrite an existing file: \(finalURL.path)"))
            }
        }

        let tempRoots = [
            Self.canonicalPath(FileManager.default.temporaryDirectory),
            Self.canonicalPath(URL(fileURLWithPath: "/tmp", isDirectory: true)),
        ]

        if restrictToTempNoOverwrite {
            let inTemp = tempRoots.contains { Self.isPath(canonicalParent, insideRoot: $0) }
            guard inTemp else {
                return .failure(.policyBlocked("Read-only sessions may only write output files inside the temporary directory"))
            }
            return .success(finalURL)
        }

        if restrictToAllowedRoots {
            var roots = tempRoots
                + allowedFileRoots.map { Self.canonicalPath(URL(fileURLWithPath: $0, isDirectory: true)) }
            if allowWorkingDirectory {
                let cwd = workingDirectory ?? FileManager.default.currentDirectoryPath
                let canonicalCWD = Self.canonicalPath(URL(fileURLWithPath: cwd, isDirectory: true))
                let canonicalHome = Self.canonicalPath(FileManager.default.homeDirectoryForCurrentUser)
                let cwdIsSafeDefault = canonicalCWD != "/" && !Self.isPath(canonicalHome, insideRoot: canonicalCWD)
                if cwdIsSafeDefault {
                    roots.append(canonicalCWD)
                }
            }
            let inAllowedRoot = roots.contains { Self.isPath(canonicalParent, insideRoot: $0) }
            guard inAllowedRoot else {
                let hint = allowWorkingDirectory
                    ? "write inside the temp directory, project working directory, or pass --allow-file <dir>"
                    : "write inside the temp directory or pass --allow-file <dir>"
                return .failure(.policyBlocked("Output path '\(finalURL.path)' is outside allowed directories (\(hint))"))
            }
        }

        return .success(finalURL)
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

    /// Resolves symlinks on the deepest existing ancestor of `url`, then re-appends any
    /// not-yet-created trailing path components so symlinked parent directories cannot
    /// escape root restrictions even when intermediate directories do not exist yet.
    private static func canonicalPathResolvingExistingAncestor(_ url: URL) -> URL {
        let fm = FileManager.default
        var current = url.standardizedFileURL
        var trailing: [String] = []
        while current.path != "/", !fm.fileExists(atPath: current.path) {
            trailing.append(current.lastPathComponent)
            current = current.deletingLastPathComponent()
        }
        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        for comp in trailing.reversed() {
            resolved.appendPathComponent(comp, isDirectory: true)
        }
        return resolved.standardizedFileURL
    }

    private static func isPath(_ candidate: String, insideRoot root: String) -> Bool {
        if root == "/" { return candidate.hasPrefix("/") }
        let normalizedRoot = root.hasSuffix("/") ? String(root.dropLast()) : root
        return candidate == normalizedRoot || candidate.hasPrefix(normalizedRoot + "/")
    }
}

// MARK: - Cryptographic Session Tokens

public nonisolated enum AgentToken {
    /// Generates a cryptographically random 256-bit hex token (64 lowercase hex characters).
    public static func generate() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            // Fallback to Swift's SystemRandomNumberGenerator (backed by arc4random_buf on macOS).
            var rng = SystemRandomNumberGenerator()
            for idx in bytes.indices {
                bytes[idx] = UInt8.random(in: 0...255, using: &rng)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Constant-time comparison for bearer session tokens.
    public static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count, !ab.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count {
            diff |= ab[i] ^ bb[i]
        }
        return diff == 0
    }
}

// MARK: - Peer Verification (macOS LOCAL_PEERCRED / LOCAL_PEERPID)

public nonisolated struct PeerProcess: Equatable, Sendable {
    public let pid: pid_t
    public let name: String
    public let executablePath: String?

    public init(pid: pid_t, name: String, executablePath: String?) {
        self.pid = pid
        self.name = name
        self.executablePath = executablePath
    }
}

public nonisolated struct PeerIdentity: Equatable, Sendable {
    public let uid: uid_t
    public let pid: pid_t?
    public let executablePath: String?
    public let ancestors: [PeerProcess]

    public init(uid: uid_t, pid: pid_t?, executablePath: String?, ancestors: [PeerProcess] = []) {
        self.uid = uid
        self.pid = pid
        self.executablePath = executablePath
        self.ancestors = ancestors
    }

    /// Best-effort human-readable caller label derived from kernel-verified peer PID + process ancestry.
    public var displayName: String {
        let directName = Self.cleanName(path: executablePath, fallback: pid.map { "pid \($0)" } ?? "unknown")
        let lowerDirect = directName.lowercased()
        let viaHop = lowerDirect == "hop" || lowerDirect == "hop-cli"

        if let caller = Self.pickCaller(from: ancestors, skipSelfHop: viaHop) {
            if viaHop {
                return "\(caller) (via hop)"
            }
            return directName
        }

        if viaHop {
            if let pid { return "hop (detached, pid \(pid))" }
            return "hop"
        }
        return directName
    }

    /// Short process chain string (e.g. `hop ← zsh ← claude`) for consent dialogs.
    public var ancestrySummary: String {
        var parts: [String] = []
        if let pid {
            let direct = Self.cleanName(path: executablePath, fallback: "pid \(pid)")
            parts.append("\(direct) (\(pid))")
        }
        for anc in ancestors.prefix(5) {
            parts.append(anc.name)
        }
        return parts.isEmpty ? "Local process (UID \(uid))" : parts.joined(separator: " ← ")
    }

    /// Reads kernel-verified peer UID, PID, executable path, and parent process ancestry from an accepted Unix socket fd.
    public static func inspect(fd: Int32) -> PeerIdentity? {
        var cred = xucred()
        var credLen = socklen_t(MemoryLayout<xucred>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &cred, &credLen) == 0 else {
            return nil
        }

        var pid: pid_t = 0
        var pidLen = socklen_t(MemoryLayout<pid_t>.size)
        let resolvedPID: pid_t? = (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &pidLen) == 0 && pid > 0) ? pid : nil

        let execPath = resolvedPID.flatMap(executablePathForPID)
        let ancestors = resolvedPID.map(inspectAncestors(of:)) ?? []
        return PeerIdentity(uid: cred.cr_uid, pid: resolvedPID, executablePath: execPath, ancestors: ancestors)
    }

    private static let wrapperProcessNames: Set<String> = [
        "sh", "bash", "zsh", "fish", "dash", "csh", "tcsh", "ksh",
        "env", "timeout", "xargs", "script", "login", "sudo", "hop", "hop-cli",
    ]

    private static let knownAgentNames: [(token: String, display: String)] = [
        ("claude", "Claude"),
        ("codex", "Codex"),
        ("antigravity", "Antigravity"),
        ("agy", "Antigravity"),
        ("cursor", "Cursor"),
        ("windsurf", "Windsurf"),
        ("opencode", "OpenCode"),
        ("aider", "Aider"),
        ("t3 code", "T3 Code"),
        ("t3-code", "T3 Code"),
    ]

    private static func matchesKnownAgent(_ anc: PeerProcess) -> String? {
        let base = anc.name.lowercased()
        let pathComponents = (anc.executablePath ?? "").lowercased().split(separator: "/").map(String.init)
        for (token, display) in knownAgentNames {
            if base == token || base.hasPrefix(token + "-") || base.hasPrefix(token + "_") || base.hasPrefix(token + " ") {
                return display
            }
            if pathComponents.contains(where: { comp in
                comp == token || comp == "\(token).app" || comp.hasPrefix("\(token)-") || comp.hasPrefix("\(token) ")
            }) {
                return display
            }
        }
        return nil
    }

    private static func pickCaller(from ancestors: [PeerProcess], skipSelfHop: Bool) -> String? {
        // First pass: look for recognized AI agents or macOS .app bundles in the chain.
        for anc in ancestors {
            if let match = matchesKnownAgent(anc) {
                return match
            }
            if let appName = appBundleName(from: anc.executablePath) {
                return appName
            }
        }
        // Second pass: first non-shell ancestor process.
        for anc in ancestors {
            let lower = anc.name.lowercased()
            if wrapperProcessNames.contains(lower) { continue }
            if !anc.name.isEmpty { return anc.name }
        }
        if !skipSelfHop, let first = ancestors.first, !first.name.isEmpty {
            return first.name
        }
        return nil
    }

    private static func appBundleName(from path: String?) -> String? {
        guard let path else { return nil }
        for component in path.split(separator: "/") where component.hasSuffix(".app") {
            let trimmed = String(component.dropLast(4))
            if !trimmed.isEmpty, !trimmed.hasSuffix(" Helper") {
                return trimmed
            }
        }
        return nil
    }

    private static func cleanName(path: String?, fallback: String) -> String {
        if let app = appBundleName(from: path) { return app }
        if let path, !path.isEmpty {
            let base = URL(fileURLWithPath: path).lastPathComponent
            if !base.isEmpty { return base }
        }
        return fallback
    }

    private static func executablePathForPID(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let len = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard len > 0 else { return nil }
        return String(cString: buf)
    }

    private static func inspectAncestors(of pid: pid_t) -> [PeerProcess] {
        var result: [PeerProcess] = []
        var seen: Set<pid_t> = [pid]
        var current = pid
        for _ in 0..<12 {
            var bsd = proc_bsdinfo()
            let expected = Int32(MemoryLayout<proc_bsdinfo>.size)
            let got = proc_pidinfo(current, PROC_PIDTBSDINFO, 0, &bsd, expected)
            guard got == expected else { break }
            let parent = pid_t(bsd.pbi_ppid)
            guard parent > 1, seen.insert(parent).inserted else { break }

            let path = executablePathForPID(parent)
            var parentBSD = proc_bsdinfo()
            var fallbackName = ""
            if proc_pidinfo(parent, PROC_PIDTBSDINFO, 0, &parentBSD, expected) == expected {
                fallbackName = withUnsafeBytes(of: parentBSD.pbi_name) { raw in
                    let bytes = raw.prefix { $0 != 0 }
                    return String(decoding: bytes, as: UTF8.self)
                }
                if fallbackName.isEmpty {
                    fallbackName = withUnsafeBytes(of: parentBSD.pbi_comm) { raw in
                        let bytes = raw.prefix { $0 != 0 }
                        return String(decoding: bytes, as: UTF8.self)
                    }
                }
            }
            let name = cleanName(path: path, fallback: fallbackName.isEmpty ? "pid \(parent)" : fallbackName)
            result.append(PeerProcess(pid: parent, name: name, executablePath: path))
            current = parent
        }
        return result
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
