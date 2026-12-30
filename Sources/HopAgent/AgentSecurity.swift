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
    fileprivate static let nonAuthoritySchemes: Set<String> = [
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

// MARK: - Domain Rules

/// Reads a domain someone typed as a rule. WebKit names a page's host in one
/// form only (lowercase, letters outside English as `xn--…`, `127.0.0.1` for
/// `127.1`), so a rule kept in any other form would never match.
/// What isn't plainly a domain is refused: a rule for the wrong one is worse
/// than none.
public nonisolated enum AgentDomain {
    /// The domain in `bücher.de`, `*.bank.com`, `bank.com:8443` or
    /// `https://bank.com/login`, as `host(_:)` writes it. `nil` when there's
    /// none a page could be on. `alone`: only for a domain by itself, with no
    /// scheme, port or path that the rule would then leave out.
    public static func rule(from typed: String, alone: Bool = false) -> String? {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        // Two domains typed in one go are refused, not cut down to the first.
        guard !text.unicodeScalars.contains(where: { $0.properties.isWhitespace || $0.properties.generalCategory == .control }) else { return nil }
        // An IPv6 address, which only has brackets as part of a URL.
        if let address = ipv6(text) { return address }

        // Where WebKit finds the host, which isn't always where `URL` does: to
        // WebKit a `\` ends it like a `/`. By scalars, or an accent after a
        // `\` would hide it. After `https:` any number of slashes will do. Only
        // a URL has a name and password before the host, or no port after a `:`.
        let address = #/(?<scheme>[hH][tT][tT][pP][sS]?:[/\\]*(?:[^/\\?#]*@)?)?(?<host>\[[^\]]*\]|[^/\\?#@:\[\]]+)(?::(?<port>[0-9]*))?(?:[/\\?#].*)?/#
        guard let match = text.wholeMatch(of: address.matchingSemantics(.unicodeScalar)) else { return nil }
        let host = match.host, isURL = match.scheme != nil
        if let port = match.port {
            guard port.isEmpty ? isURL : UInt16(port) != nil else { return nil }
            // `tel:12345` isn't a site called tel.
            if !isURL, otherSchemes.contains(host.lowercased()) { return nil }
        }
        if alone, host.startIndex != text.startIndex || host.endIndex != text.endIndex { return nil }
        if host.hasPrefix("[") { return ipv6(host.dropFirst().dropLast()) }

        // Subdomains are always included, so `*.` in front adds nothing, nor
        // does the `.` that cookies have.
        let name = host.hasPrefix("*.") ? host.dropFirst(2) : host.hasPrefix(".") && !isURL ? host.dropFirst() : host
        guard let decoded = name.removingPercentEncoding, let rule = self.host(decoded) else { return nil }
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-_")
        let labels = rule.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy(allowed.contains) }) else { return nil }
        // An IP address has no subdomains.
        guard name.startIndex == host.startIndex || !endsInNumber(labels) else { return nil }
        return rule
    }

    /// A page's host in the form rules are kept in: as WebKit writes it, less
    /// the dot it can end in and an IPv6 address's brackets. `nil` if no page
    /// could be on it.
    static func host(_ host: String) -> String? {
        if let address = ipv6(host) { return address }
        // Foundation gives up on a whole name for one label it won't have, such
        // as `my--bank`, which WebKit takes. The others still have to be read.
        var name = encoded(host) ?? host.unicodeScalars.split(omittingEmptySubsequences: false) { ".。．｡".unicodeScalars.contains($0) }
            .map { label in
                let label = String(label)
                return label.allSatisfy(\.isASCII) ? label.lowercased() : encoded(label) ?? label
            }
            .joined(separator: ".")
        guard !name.isEmpty else { return nil }
        if name.hasSuffix(".") { name.removeLast() }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        return endsInNumber(labels) ? ipv4(labels) : name
    }

    /// Lowercase, with letters outside English as `xn--…`. `nil` when
    /// Foundation can't, and would write them as `%C3%BC` instead.
    private static func encoded(_ name: String) -> String? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = name
        return components.encodedHost.flatMap { $0.contains("%") ? nil : $0.lowercased() }
    }

    /// Schemes a colon and a number can follow, as if they were a site and its port.
    private static let otherSchemes = AgentURLParser.nonAuthoritySchemes.union(["http", "https", "ws", "wss", "ftp", "file"])

    /// The rule to show someone: `bücher.de`, not `xn--bcher-kva.de`.
    public static func displayName(_ rule: String) -> String {
        URLComponents(string: "https://\(rule)")?.host ?? rule
    }

    /// A name that ends in a number is an IPv4 address, or nothing.
    private static func endsInNumber(_ labels: [Substring]) -> Bool {
        guard let last = labels.last, !last.isEmpty else { return false }
        return last.allSatisfy(\.isNumber) || (last.hasPrefix("0x") && last.dropFirst(2).allSatisfy(\.isHexDigit))
    }

    /// An IPv4 address in any form WebKit reads (`127.1`, `0x7f.1`, `2130706433`),
    /// written out. `inet_aton` reads some differently: it wraps a number that's too big.
    private static func ipv4(_ labels: [Substring]) -> String? {
        guard labels.count <= 4 else { return nil }
        var address: UInt64 = 0
        for (index, label) in labels.enumerated() {
            guard !label.isEmpty else { return nil }
            let (digits, radix): (Substring, UInt64) = label.hasPrefix("0x") ? (label.dropFirst(2), 16) : label.hasPrefix("0") ? (label, 8) : (label, 10)
            var number: UInt64 = 0
            for digit in digits {
                guard let value = digit.hexDigitValue, value < radix else { return nil }
                number = number * radix + UInt64(value)
                guard number <= UInt32.max else { return nil }
            }
            // The last number fills whatever the ones before it left.
            let bits = index == labels.count - 1 ? UInt64(8 * (4 - index)) : 8
            guard number < 1 << bits else { return nil }
            address = address << bits | number
        }
        return [24, 16, 8, 0].map { String(address >> $0 & 0xFF) }.joined(separator: ".")
    }

    /// An IPv6 address without brackets, in its shortest form.
    private static func ipv6(_ text: some StringProtocol) -> String? {
        // `inet_pton` takes more than a URL can have: a network interface
        // (`fe80::1%en0`), more zeros in front (`::00001`, `::ffff:0177.0.0.1`), and
        // anything after a NUL.
        guard text.contains(":"), text.unicodeScalars.allSatisfy({ $0.properties.isASCIIHexDigit || $0 == ":" || $0 == "." }),
              text.split(separator: ":").allSatisfy({ part in
                  part.contains(".") ? part.split(separator: ".").allSatisfy { $0 == "0" || !$0.hasPrefix("0") } : part.count <= 4
              }) else { return nil }
        var address = in6_addr()
        guard inet_pton(AF_INET6, String(text), &address) == 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        return String(cString: buffer)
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
    public var allowedDomains: [String] {
        didSet { allowedDomains = Self.allowRules(allowedDomains) }
    }
    /// Hosts (and their subdomains) that are always blocked.
    public var deniedDomains: [String] {
        didSet { deniedDomains = Self.denyRules(deniedDomains) }
    }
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
        self.allowedDomains = Self.allowRules(allowedDomains)
        self.deniedDomains = Self.denyRules(deniedDomains)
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

    /// One that names no domain is kept empty, which matches nothing: an
    /// allow-list with no rules left would allow every site.
    private static func allowRules(_ typed: [String]) -> [String] {
        typed.map { AgentDomain.rule(from: $0, alone: true) ?? "" }
    }

    private static func denyRules(_ typed: [String]) -> [String] {
        typed.compactMap { AgentDomain.rule(from: $0) }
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
            guard let named = url.host, !named.isEmpty else {
                return .failure(.invalidParams("URL has no host: \(url.absoluteString)"))
            }
            let host = AgentDomain.host(named) ?? named.lowercased()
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

    /// Whether `host` is the domain a rule names, or one of its subdomains.
    private static func hostMatches(_ host: String, rule: String) -> Bool {
        let host = host.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return !rule.isEmpty && (host == rule || host.hasSuffix("." + rule))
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
