import Foundation

/// Parsed global options for the `hop` CLI.
public nonisolated struct CLIGlobalOptions: Equatable, Sendable {
    public var session = "default"
    public var sessionExplicit = false
    public var live = false
    public var token: String?
    public var debug = false
    public var json = false
    public var tab: String?
    public var socketOverride: String?
    public var timeout: TimeInterval = 35.0
    public var timeoutExplicit = false
    public var headed = false
    public var viewport: ViewportSize?
    public var allowFiles: [String] = []
    public var allowDomains: [String] = []
    public var denyDomains: [String] = []
    public var allowEval = true
    public var idleTimeout: TimeInterval = 900
    public var idleTimeoutExplicit = false

    public init() {}

    public var sessionPolicyFlagNames: [String] {
        var flags: [String] = []
        if !allowFiles.isEmpty { flags.append("--allow-file") }
        if !allowDomains.isEmpty { flags.append("--allow-domain") }
        if !denyDomains.isEmpty { flags.append("--deny-domain") }
        if !allowEval { flags.append("--no-eval") }
        return flags
    }

    public var sessionStartupFlagNames: [String] {
        var flags = sessionPolicyFlagNames
        if headed { flags.append("--headed") }
        if viewport != nil { flags.append("--viewport") }
        if idleTimeoutExplicit { flags.append("--idle-timeout") }
        return flags
    }

    public var headlessOnlyLiveFlagNames: [String] {
        var flags: [String] = []
        if !allowDomains.isEmpty { flags.append("--allow-domain") }
        if !denyDomains.isEmpty { flags.append("--deny-domain") }
        if !allowEval { flags.append("--no-eval") }
        if headed { flags.append("--headed") }
        if viewport != nil { flags.append("--viewport") }
        if idleTimeoutExplicit { flags.append("--idle-timeout") }
        return flags
    }

    public var hasSessionStartupFlags: Bool {
        !sessionStartupFlagNames.isEmpty
    }

    public func socketURL() throws -> URL {
        if live {
            return try liveSocketURL()
        }
        if let override = socketOverride ?? ProcessInfo.processInfo.environment["HOP_AGENT_SOCKET"], !override.isEmpty {
            try AgentPaths.validateSocketPath(override)
            return URL(fileURLWithPath: override)
        }
        return try AgentPaths.socketURL(session: session)
    }

    public func liveSocketURL() throws -> URL {
        if let override = socketOverride, !override.isEmpty {
            try AgentPaths.validateSocketPath(override)
            return URL(fileURLWithPath: override)
        }
        let url = AgentPaths.defaultLiveSocketURL()
        try AgentPaths.validateSocketPath(url.path)
        return url
    }

    public func resolvedToken() -> String? {
        if let token, !token.isEmpty { return token }
        if let env = ProcessInfo.processInfo.environment["HOP_AGENT_TOKEN"], !env.isEmpty { return env }
        return nil
    }

    public func daemonArguments(socketURL: URL) -> [String] {
        var args = ["daemon", "--session", session, "--socket", socketURL.path]
        if headed { args.append("--headed") }
        if let vp = viewport { args += ["--viewport", "\(vp.width)x\(vp.height)"] }
        for dir in allowFiles { args += ["--allow-file", dir] }
        for host in allowDomains { args += ["--allow-domain", host] }
        for host in denyDomains { args += ["--deny-domain", host] }
        if !allowEval { args.append("--no-eval") }
        args += ["--idle-timeout", String(idleTimeout)]
        return args
    }
}

/// Strict CLI parser:
/// - Global flags are parsed BEFORE the subcommand.
/// - Once the subcommand is seen, global flags are NOT swallowed (so `hop type --json`,
///   `hop fill @e1 --headed`, `hop eval "--timeout"` preserve their literal arguments),
///   except on `open` / `daemon` (which accept session-startup flags) and `--json` on
///   structured/read-only commands.
public nonisolated enum AgentCLIParser {
    private static let freeTextCommands: Set<String> = [
        "type", "fill", "eval", "press", "dialog", "select", "call",
    ]

    private static let startupFlagCommands: Set<String> = [
        "open", "daemon", "connect", "mcp",
    ]

    public static func parse(_ rawArgs: [String]) throws -> (CLIGlobalOptions, String, [String]) {
        var globals = CLIGlobalOptions()
        var remaining: [String] = []
        var command: String?
        var i = 0

        func nextValue(_ flag: String) throws -> String {
            guard i + 1 < rawArgs.count else {
                throw AgentError.invalidParams("Option \(flag) requires a value")
            }
            i += 1
            return rawArgs[i]
        }

        while i < rawArgs.count {
            let arg = rawArgs[i]
            if arg == "--" {
                if command == nil {
                    // Nothing left to parse as flags; treat next token as command if present.
                    if i + 1 < rawArgs.count {
                        command = rawArgs[i + 1]
                        remaining.append(contentsOf: rawArgs[(i + 2)...])
                    }
                } else {
                    remaining.append(contentsOf: rawArgs[(i + 1)...])
                }
                break
            }

            if let cmd = command {
                // After the command: never swallow arguments of free-text commands.
                if freeTextCommands.contains(cmd) {
                    remaining.append(arg)
                    i += 1
                    continue
                }
                // Allow common transport/targeting flags anywhere on non-free-text commands for ergonomics.
                if try consumeTrailingCommonFlag(arg, globals: &globals, nextValue: nextValue) {
                    i += 1
                    continue
                }
                // Allow session startup flags directly on `hop open ...`, `hop connect ...`, and `hop daemon ...`.
                if startupFlagCommands.contains(cmd) {
                    if try consumeGlobalFlag(arg, globals: &globals, nextValue: nextValue) {
                        i += 1
                        continue
                    }
                }
                remaining.append(arg)
                i += 1
                continue
            }

            // Before the subcommand: parse all global options.
            if try consumeGlobalFlag(arg, globals: &globals, nextValue: nextValue) {
                i += 1
                continue
            }
            if arg.hasPrefix("-"), arg != "-h", arg != "--help" {
                throw AgentError.invalidParams("Unknown global option '\(arg)'. Run 'hop help' for usage.")
            }
            command = arg
            i += 1
        }

        guard let cmd = command else {
            return (globals, "help", [])
        }
        return (globals, cmd, remaining)
    }

    private static func consumeTrailingCommonFlag(
        _ arg: String,
        globals: inout CLIGlobalOptions,
        nextValue: (String) throws -> String
    ) throws -> Bool {
        switch arg {
        case "--live":
            globals.live = true
            return true
        case "--token":
            globals.token = try nextValue(arg)
            return true
        case "--debug":
            globals.debug = true
            return true
        case "--json":
            globals.json = true
            return true
        case "--tab":
            globals.tab = try nextValue(arg)
            return true
        case "--socket":
            globals.socketOverride = try nextValue(arg)
            return true
        case "--timeout":
            let v = try nextValue(arg)
            guard let secs = Double(v), secs.isFinite, secs >= 0.5, secs <= 300.0 else {
                throw AgentError.invalidParams("--timeout must be between 0.5 and 300 seconds")
            }
            globals.timeout = secs
            globals.timeoutExplicit = true
            return true
        default:
            return false
        }
    }

    private static func consumeGlobalFlag(
        _ arg: String,
        globals: inout CLIGlobalOptions,
        nextValue: (String) throws -> String
    ) throws -> Bool {
        if try consumeTrailingCommonFlag(arg, globals: &globals, nextValue: nextValue) {
            return true
        }
        switch arg {
        case "--session":
            globals.session = try nextValue(arg)
            globals.sessionExplicit = true
            return true
        case "--headed":
            globals.headed = true
            return true
        case "--viewport":
            let v = try nextValue(arg)
            guard let vp = ViewportSize.parse(v) else {
                throw AgentError.invalidParams("Invalid --viewport '\(v)' (expected WxH like 1280x800)")
            }
            globals.viewport = vp
            return true
        case "--allow-file":
            globals.allowFiles.append(try nextValue(arg))
            return true
        case "--allow-domain":
            let typed = try nextValue(arg)
            // One that starts with `-` is the next option, after a domain left out.
            guard let domain = AgentDomain.rule(from: typed, alone: true), !domain.hasPrefix("-") else {
                throw AgentError.invalidParams("--allow-domain takes a domain on its own, such as example.com, not '\(typed)'")
            }
            globals.allowDomains.append(domain)
            return true
        case "--deny-domain":
            let typed = try nextValue(arg)
            guard let domain = AgentDomain.rule(from: typed), !domain.hasPrefix("-") else {
                throw AgentError.invalidParams("--deny-domain takes a domain, such as example.com, not '\(typed)'")
            }
            globals.denyDomains.append(domain)
            return true
        case "--no-eval":
            globals.allowEval = false
            return true
        case "--idle-timeout":
            let v = try nextValue(arg)
            guard let secs = Double(v), secs.isFinite, secs >= 0, secs <= 86_400.0 else {
                throw AgentError.invalidParams("--idle-timeout must be between 0 and 86400 seconds")
            }
            globals.idleTimeout = secs
            globals.idleTimeoutExplicit = true
            return true
        default:
            return false
        }
    }
}
