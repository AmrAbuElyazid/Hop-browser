import AppKit
import Darwin
import Foundation
import HopAgent

// MARK: - Executable Resolution

private nonisolated func currentExecutableURL() -> URL {
    var size: UInt32 = 0
    _ = _NSGetExecutablePath(nil, &size)
    var buf = [CChar](repeating: 0, count: Int(size) + 1)
    if _NSGetExecutablePath(&buf, &size) == 0 {
        let raw = String(cString: buf)
        return URL(fileURLWithPath: raw).resolvingSymlinksInPath()
    }
    return URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
}

private nonisolated func printError(_ message: String) {
    FileHandle.standardError.write(Data("hop: \(message)\n".utf8))
}

private nonisolated func printUsage() {
    let text = """
    Hop Browser Agent CLI

    Usage:
      hop [global-options] <command> [args...]

    Global options (pass before <command>):
      --session <name>        Named headless session (default: "default")
      --live                  Target running Hop.app (requires Settings -> Agents)
      --token <token>         Live Hop session token (prefer HOP_AGENT_TOKEN env var; argv is visible to ps)
      --debug                 Enable opt-in console/network capture on live tab
      --tab <id>              Target a specific tab ID
      --json                  Print raw JSON response
      --timeout <sec>         Request timeout in seconds (0.5–300, default: 35)
      --socket <path>         Explicit Unix socket path (must be in a 0700 dir)
      --headed                Show a visible window for a new session
      --viewport <WxH>        Initial viewport for a new session (default: 1280x800)
      --allow-file <dir>      Allow file:// URLs & uploads inside <dir> (repeatable)
      --allow-domain <host>   Restrict navigation/iframes to <host> and its subdomains (repeatable)
      --deny-domain <host>    Block navigation/iframes to <host> and its subdomains (repeatable)
      --no-eval               Disable JavaScript eval for a new session
      --idle-timeout <sec>    Headless daemon idle shutdown (default: 900; 0 disables)

    Commands:
      open <url> [--new-tab] [--debug]   Open URL (auto-starts headless session)
      goto <url>                         Navigate current tab to URL
      back | forward | reload            History and reload
      tabs | tab <id> | close [id]       List, switch, or close tabs
      snapshot [-i] [-c] [--selector s] [--depth N] [--max-chars N]
                                         Compact ARIA snapshot with @e1 refs
      text [--reader] [--selector s] [--max-chars N]
                                         Extract article or page text
      screenshot [path] [--full] [--element <@ref|css>] [--retina]
                                         Capture 1x PNG screenshot (--retina for 2x; temp dir, --allow-file roots, or headless cwd)
      pdf [text|outline|fields|save <path>]
                                         Read or export PDF (temp dir, --allow-file roots, or headless cwd)
      click <@ref|css> [--double|--right|--middle] [--trusted]
      hover <@ref|css>
      fill <@ref|css> <value>
      type <text>
      press <key> [--trusted]            e.g. Enter, Tab, Escape, Cmd+K
      select <@ref|css> <value>
      check <@ref|css> [--off]
      scroll <up|down|left|right|top|bottom|to <@ref|css>> [px]
      upload <@ref|css> <file>
      dialog [accept|dismiss [text] | --clear]
                                         Arm next JS dialog response, list history, or clear history
      wait [--load|--idle|--selector s|--text s|--url glob|--ms N]
      console [--level error|warn|all] [--clear]
      network [--failed] [--clear]
      eval <expression>
      tools                              List experimental WebMCP tools on page
      call <tool-name> [json-args]       Invoke a WebMCP tool on page
      cookies [list|clear]               List cookies, or clear the current site's
      viewport <WxH>
      show                               Show headless window, or switch Hop to tab in --live mode
      status | sessions | close-session [name]

    Live Hop.app commands (--live):
      connect [--scope agent|current|all] [--space <name>] [--readonly]
              [--allow-eval] [--allow-file <dir>] [--debug] [--export]
                                         Request approval in Hop (default scope: agent) & mint token
      disconnect                         Revoke current live Hop session token
      spaces                             List allowed non-Private Spaces
      space <name-or-id>                 Switch to an allowed Space
      split <tab-id-or-url>              Open tab or URL in Split View beside active tab
      debug [on|off|status]              Check or toggle opt-in capture on tab (requires --debug approval)

    MCP Server & Utilities:
      mcp [--live [--scope agent|current|all] [--space <name>] [--readonly]
           [--allow-eval] [--name <label>]] [--session <name>]
                                         Run stdio JSON-RPC 2.0 MCP server (auto-closes ephemeral headless
                                         session on exit; pass --session <name> to share a persistent one)
      skill [install [claude|codex|agy|all]]
                                         Print or install SKILL.md for coding agents
      help                               Show this help
    """
    print(text)
}

// MARK: - Daemon Runner

private func runDaemon(globals: CLIGlobalOptions) -> Int32 {
    // Detach into our own session so parent shell termination doesn't kill the daemon.
    _ = Darwin.setsid()
    Darwin.signal(SIGPIPE, SIG_IGN)
    Darwin.signal(SIGTERM, SIG_IGN)
    Darwin.signal(SIGINT, SIG_IGN)

    let socketURL: URL
    do {
        socketURL = try globals.socketURL()
    } catch let err as AgentError {
        printError(err.message)
        return 1
    } catch {
        printError(error.localizedDescription)
        return 1
    }

    let app = NSApplication.shared
    app.setActivationPolicy(globals.headed ? .regular : .prohibited)

    let policy = AgentPolicy(
        allowedFileRoots: globals.allowFiles,
        allowedDomains: globals.allowDomains,
        deniedDomains: globals.denyDomains,
        allowEval: globals.allowEval,
        idleTimeoutSeconds: globals.idleTimeout
    )

    var serverRef: AgentSocketServer?
    var sessionRef: HeadlessSession?

    let shutdown: @MainActor () -> Void = {
        serverRef?.stop()
        sessionRef?.stop()
        app.terminate(nil)
    }

    let session = HeadlessSession(
        sessionName: globals.session,
        policy: policy,
        viewport: globals.viewport ?? ViewportSize(width: 1280, height: 800),
        headed: globals.headed,
        onShutdownRequested: shutdown
    )
    sessionRef = session

    let server = AgentSocketServer(
        socketURL: socketURL,
        maxFrameBytes: policy.maxFrameBytes,
        handler: { request, peer in
            await session.handle(request, peer: peer)
        },
        afterResponseWritten: { request, response in
            if request.method == "close_session", response.ok {
                Task { @MainActor in shutdown() }
            }
        }
    )
    serverRef = server

    do {
        try server.start()
    } catch let err as AgentError {
        printError(err.message)
        session.stop()
        return 1
    } catch {
        printError(error.localizedDescription)
        session.stop()
        return 1
    }

    let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    termSource.setEventHandler { MainActor.assumeIsolated { shutdown() } }
    termSource.resume()

    let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    intSource.setEventHandler { MainActor.assumeIsolated { shutdown() } }
    intSource.resume()

    withExtendedLifetime((termSource, intSource, server, session)) {
        app.run()
    }
    return 0
}

/// Ensures a headless daemon is listening on `socketURL`, using an advisory spawn lock so
/// concurrent `hop open` calls never spawn duplicate daemons or unlink each other's sockets.
/// Returns `true` if this call spawned a new daemon, or `false` if one was already running.
@discardableResult
private nonisolated func ensureDaemonRunning(
    globals: CLIGlobalOptions,
    socketURL: URL,
    rejectPolicyFlagsIfRunning: Bool = true,
    warnStartupFlagsIfRunning: Bool = true
) throws -> Bool {
    func checkExistingSessionFlags() throws {
        if rejectPolicyFlagsIfRunning {
            let policyFlags = globals.sessionPolicyFlagNames
            if !policyFlags.isEmpty {
                throw AgentError.policyBlocked(
                    "Session '\(globals.session)' is already running; policy options (\(policyFlags.joined(separator: ", "))) only apply when starting a new session. Use a fresh --session or run 'hop close-session' first."
                )
            }
        }
        if warnStartupFlagsIfRunning && globals.hasSessionStartupFlags {
            printError("warning: session '\(globals.session)' is already running; startup flags (\(globals.sessionStartupFlagNames.joined(separator: ", "))) only apply when starting a new session")
        }
    }

    if AgentSocketProbe.isListening(at: socketURL) {
        try checkExistingSessionFlags()
        return false
    }

    try AgentPaths.ensureSecureDirectory(socketURL.deletingLastPathComponent())
    let spawnLockURL = AgentPaths.spawnLockURL(for: socketURL)
    guard let spawnLock = try AdvisoryFileLock.acquire(at: spawnLockURL) else {
        throw AgentError.internalError("Failed to acquire daemon startup lock")
    }
    defer { spawnLock.unlock() }

    // Re-check under the startup lock: another concurrent process may have just spawned it.
    if AgentSocketProbe.isListening(at: socketURL) {
        try checkExistingSessionFlags()
        return false
    }

    let process = Process()
    process.executableURL = currentExecutableURL()
    process.arguments = globals.daemonArguments(socketURL: socketURL)
    process.standardInput = FileHandle.nullDevice

    if let logPath = ProcessInfo.processInfo.environment["HOP_DAEMON_LOG"], !logPath.isEmpty {
        let logURL = URL(fileURLWithPath: logPath)
        FileManager.default.createFile(atPath: logPath, contents: nil)
        if let fh = try? FileHandle(forWritingTo: logURL) {
            fh.seekToEndOfFile()
            process.standardOutput = fh
            process.standardError = fh
        }
    } else {
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
    }

    try process.run()

    let deadline = ContinuousClock.now + .seconds(8)
    while ContinuousClock.now < deadline {
        if AgentSocketProbe.isListening(at: socketURL) {
            return true
        }
        if !process.isRunning {
            if AgentSocketProbe.isListening(at: socketURL) {
                return true
            }
            throw AgentError.internalError("Headless Hop daemon exited early (status \(process.terminationStatus))")
        }
        usleep(25_000)
    }
    throw AgentError.timeout("Timed out waiting for headless Hop daemon to start")
}

// MARK: - MCP Stdio Runner

private nonisolated final class MCPBackendState: @unchecked Sendable {
    private let lock = NSLock()
    private var _startedDaemonByUs = false
    private var _liveToken: String?
    private var _mintedLiveTokenByUs = false
    private var _cleanupCompleted = false

    init(initialLiveToken: String?) {
        self._liveToken = initialLiveToken
    }

    var startedDaemonByUs: Bool {
        get { lock.withLock { _startedDaemonByUs } }
        set { lock.withLock { _startedDaemonByUs = newValue } }
    }

    var liveToken: String? {
        get { lock.withLock { _liveToken } }
        set { lock.withLock { _liveToken = newValue } }
    }

    /// Stores a newly minted live token. Returns `false` if MCP shutdown cleanup already ran
    /// (in which case the caller should immediately disconnect the late-minted token).
    @discardableResult
    func setMintedLiveToken(_ token: String) -> Bool {
        lock.withLock {
            if _cleanupCompleted { return false }
            _liveToken = token
            _mintedLiveTokenByUs = true
            return true
        }
    }

    func clearLiveToken() {
        lock.withLock {
            _liveToken = nil
            _mintedLiveTokenByUs = false
        }
    }

    func beginCleanupAndSnapshot() -> (startedDaemon: Bool, mintedToken: String?) {
        lock.withLock {
            _cleanupCompleted = true
            let tok = _mintedLiveTokenByUs ? _liveToken : nil
            _liveToken = nil
            _mintedLiveTokenByUs = false
            return (_startedDaemonByUs, tok)
        }
    }
}

private nonisolated final class StopPipeSignaler: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var writeFD: Int32

    init(writeFD: Int32) {
        self.writeFD = writeFD
    }

    func trigger() {
        lock.withLock {
            stopped = true
            if writeFD >= 0 {
                var byte: UInt8 = 1
                _ = Darwin.write(writeFD, &byte, 1)
            }
        }
    }

    func closeWriteEnd() {
        lock.withLock {
            if writeFD >= 0 {
                Darwin.close(writeFD)
                writeFD = -1
            }
        }
    }

    var isStopped: Bool {
        lock.withLock { stopped }
    }
}

private nonisolated func runMCPCommand(globals: CLIGlobalOptions, args: [String]) -> Int32 {
    var effectiveGlobals = globals
    var connectParams: [String: JSONValue] = [:]
    var liveOnlyFlagsUsed: [String] = []

    var i = 0
    while i < args.count {
        switch args[i] {
        case "--scope":
            guard i + 1 < args.count else {
                printError("--scope requires agent, current, or all")
                return 2
            }
            liveOnlyFlagsUsed.append("--scope")
            i += 1
            guard let parsed = AgentLiveScope.parseCLI(args[i]) else {
                printError("Invalid --scope '\(args[i])' (expected agent, current, or all)")
                return 2
            }
            connectParams["scope"] = .string(parsed.rawValue)
        case "--space":
            guard i + 1 < args.count else {
                printError("--space requires a Space name")
                return 2
            }
            liveOnlyFlagsUsed.append("--space")
            i += 1
            connectParams["spaceName"] = .string(args[i])
        case "--readonly", "--read-only":
            liveOnlyFlagsUsed.append(args[i])
            connectParams["readOnly"] = .bool(true)
        case "--allow-eval":
            liveOnlyFlagsUsed.append("--allow-eval")
            connectParams["allowEval"] = .bool(true)
        case "--name":
            guard i + 1 < args.count else {
                printError("--name requires a value")
                return 2
            }
            liveOnlyFlagsUsed.append("--name")
            i += 1
            connectParams["clientName"] = .string(args[i])
        default:
            printError("Unknown mcp option '\(args[i])'")
            return 2
        }
        i += 1
    }

    if !effectiveGlobals.live && !liveOnlyFlagsUsed.isEmpty {
        printError("Options \(liveOnlyFlagsUsed.joined(separator: ", ")) are only supported with 'hop mcp --live'")
        return 2
    }
    if effectiveGlobals.live {
        let badLiveFlags = effectiveGlobals.headlessOnlyLiveFlagNames
        if !badLiveFlags.isEmpty {
            printError("Options \(badLiveFlags.joined(separator: ", ")) only apply to headless sessions, not 'hop mcp --live' (configure live restrictions in Hop Settings → Agents and the consent prompt)")
            return 2
        }
    }

    if !effectiveGlobals.allowFiles.isEmpty {
        let resolvedPaths = effectiveGlobals.allowFiles.map { raw in
            URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).standardizedFileURL.path
        }
        connectParams["allowFiles"] = .array(resolvedPaths.map { .string($0) })
    }
    if effectiveGlobals.debug {
        connectParams["debug"] = .bool(true)
    }

    // In headless mode with no explicit --session/--socket/HOP_AGENT_SOCKET, isolate this MCP server
    // to its own ephemeral daemon so closing the MCP host automatically shuts down its browser daemon.
    let envSocket = ProcessInfo.processInfo.environment["HOP_AGENT_SOCKET"]
    let hasExplicitSocket = effectiveGlobals.socketOverride != nil || (envSocket != nil && !envSocket!.isEmpty)
    let ownsEphemeralHeadless = !effectiveGlobals.live && !effectiveGlobals.sessionExplicit && !hasExplicitSocket
    if ownsEphemeralHeadless {
        effectiveGlobals.session = "mcp-\(getpid())"
    }

    let socketURL: URL
    do {
        socketURL = try effectiveGlobals.socketURL()
    } catch let err as AgentError {
        printError(err.message)
        return 2
    } catch {
        printError(error.localizedDescription)
        return 2
    }

    // If attaching `hop mcp` to an already-running named headless session, fail upfront if
    // policy flags were passed so callers never believe those restrictions are active.
    if !effectiveGlobals.live && !ownsEphemeralHeadless && AgentSocketProbe.isListening(at: socketURL) {
        let policyFlags = effectiveGlobals.sessionPolicyFlagNames
        if !policyFlags.isEmpty {
            printError("Session '\(effectiveGlobals.session)' is already running; policy options (\(policyFlags.joined(separator: ", "))) only apply when starting a new session. Use a fresh --session or run 'hop close-session' first.")
            return 2
        }
    }

    // Self-pipe + DispatchSource signal delivery avoids async-signal races and works regardless of
    // which thread receives SIGTERM/SIGINT.
    var stopPipe: [Int32] = [-1, -1]
    guard Darwin.pipe(&stopPipe) == 0 else {
        printError("Failed to create signal pipe")
        return 1
    }
    for fd in stopPipe {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let cur = fcntl(fd, F_GETFL)
        if cur >= 0 { _ = fcntl(fd, F_SETFL, cur | O_NONBLOCK) }
    }
    let stopReadFD = stopPipe[0]
    let stopSignaler = StopPipeSignaler(writeFD: stopPipe[1])

    Darwin.signal(SIGTERM, SIG_IGN)
    Darwin.signal(SIGINT, SIG_IGN)
    let signalQueue = DispatchQueue(label: "sh.amr.hop.mcp.signals", qos: .utility)
    let wakeStop: @Sendable () -> Void = {
        stopSignaler.trigger()
    }
    let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
    termSource.setEventHandler(handler: wakeStop)
    termSource.resume()
    let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
    intSource.setEventHandler(handler: wakeStop)
    intSource.resume()

    let state = MCPBackendState(initialLiveToken: effectiveGlobals.live ? effectiveGlobals.resolvedToken() : nil)
    let frozenGlobals = effectiveGlobals
    let frozenConnectParams = connectParams

    defer {
        termSource.cancel()
        intSource.cancel()
        stopSignaler.closeWriteEnd()
        Darwin.close(stopReadFD)
        let (startedDaemon, mintedToken) = state.beginCleanupAndSnapshot()
        if frozenGlobals.live {
            if let tok = mintedToken, AgentSocketProbe.isListening(at: socketURL) {
                let client = AgentSocketClient(socketURL: socketURL)
                _ = try? client.send(AgentRequest(method: "disconnect", token: tok), timeout: 3.0)
            }
        } else if ownsEphemeralHeadless && startedDaemon && AgentSocketProbe.isListening(at: socketURL) {
            let client = AgentSocketClient(socketURL: socketURL)
            _ = try? client.send(AgentRequest(method: "close_session"), timeout: 3.0)
        }
    }

    let mcp = AgentMCPServer(
        modeDescription: frozenGlobals.live ? "live" : "headless",
        defaultTimeoutSeconds: frozenGlobals.timeout
    ) { request, autoStart, timeoutSeconds, cancellation in
        do {
            if frozenGlobals.live {
                guard AgentSocketProbe.isListening(at: socketURL) else {
                    return .failure(
                        id: request.id,
                        error: .notFound("Live Hop agent server is not running. Open Hop and enable Settings → Agents → Allow local AI agents to control Hop.")
                    )
                }
                let client = AgentSocketClient(socketURL: socketURL)
                if state.liveToken == nil {
                    var handshakeParams = frozenConnectParams
                    // Keep server request timeout above LiveAgentServer's approval timeout so
                    // timeouts always report the clear approval message rather than a socket race.
                    let approvalSecs: TimeInterval
                    if frozenGlobals.timeoutExplicit {
                        approvalSecs = max(5.0, min(180.0, frozenGlobals.timeout))
                        handshakeParams["timeout"] = .double(approvalSecs)
                    } else {
                        approvalSecs = 65.0
                    }
                    let req = AgentRequest(method: "request_session", params: handshakeParams)
                    let resp = try client.send(req, timeout: approvalSecs + 5.0, cancellation: cancellation)
                    guard resp.ok, let minted = resp.result?["token"]?.stringValue, !minted.isEmpty else {
                        return .failure(id: request.id, error: resp.error ?? .unauthorized("Live Hop connection was not approved"))
                    }
                    if !state.setMintedLiveToken(minted) {
                        _ = try? client.send(AgentRequest(method: "disconnect", token: minted), timeout: 3.0)
                        return .failure(id: request.id, error: .unauthorized("MCP server is shutting down"))
                    }
                }
                let authed = AgentRequest(id: request.id, method: request.method, params: request.params, token: state.liveToken)
                let resp = try client.send(authed, timeout: timeoutSeconds, cancellation: cancellation)
                if !resp.ok, resp.error?.code == "unauthorized" {
                    state.clearLiveToken()
                }
                return resp
            } else {
                if autoStart {
                    let startedByUs = state.startedDaemonByUs
                    let spawned = try ensureDaemonRunning(
                        globals: frozenGlobals,
                        socketURL: socketURL,
                        rejectPolicyFlagsIfRunning: !startedByUs,
                        warnStartupFlagsIfRunning: !startedByUs
                    )
                    if spawned { state.startedDaemonByUs = true }
                } else if !AgentSocketProbe.isListening(at: socketURL) {
                    return .failure(
                        id: request.id,
                        error: .notFound("No headless Hop session is running yet. Call browser_open first.")
                    )
                }
                let client = AgentSocketClient(socketURL: socketURL)
                return try client.send(request, timeout: timeoutSeconds, cancellation: cancellation)
            }
        } catch let err as AgentError {
            return .failure(id: request.id, error: err)
        } catch {
            return .failure(id: request.id, error: .internalError(error.localizedDescription))
        }
    }

    withExtendedLifetime((termSource, intSource)) {
        mcp.runStdio(stopFD: stopReadFD, shouldStop: { stopSignaler.isStopped })
    }
    return 0
}

// MARK: - Skill Installer

private nonisolated func runSkillCommand(_ args: [String]) throws {
    if args.isEmpty || args[0] == "print" {
        print(AgentSkill.markdown)
        return
    }
    guard args[0] == "install" else {
        throw AgentError.invalidParams("Usage: hop skill [install [claude|codex|agy|all]]")
    }
    let home = FileManager.default.homeDirectoryForCurrentUser
    let requested = args.count > 1 ? args[1].lowercased() : "all"
    let selected: [AgentSkill.Target]
    if requested == "all" {
        selected = AgentSkill.targets
    } else if let found = AgentSkill.targets.first(where: { $0.id == requested }) {
        selected = [found]
    } else {
        throw AgentError.invalidParams("Unknown skill target '\(requested)' (use claude, codex, agy, or all)")
    }
    for target in selected {
        let url = try AgentSkill.install(for: target, home: home)
        print("Installed \(target.id) skill -> \(url.path)")
    }
}

// MARK: - Request Builder & Output Formatter

private nonisolated struct BuiltCLIRequest {
    let request: AgentRequest
    let autoStart: Bool
    let exportTokenShell: Bool
}

private nonisolated func buildRequest(command: String, args: [String], globals: CLIGlobalOptions) throws -> BuiltCLIRequest {
    var params: [String: JSONValue] = [:]
    if let tab = globals.tab { params["tab"] = .string(tab) }
    let token = globals.live ? globals.resolvedToken() : nil
    var autoStart = false
    var exportTokenShell = false

    func make(_ method: String, autoStart: Bool = false, exportTokenShell: Bool = false, includeToken: Bool = true) -> BuiltCLIRequest {
        BuiltCLIRequest(
            request: AgentRequest(method: method, params: params, token: includeToken ? token : nil),
            autoStart: autoStart,
            exportTokenShell: exportTokenShell
        )
    }

    func requireArg(_ idx: Int, usage: String) throws -> String {
        guard idx < args.count else { throw AgentError.invalidParams("Usage: \(usage)") }
        return args[idx]
    }

    // The commands below that read their arguments by position. One left over
    // may be a --session meant to pick where the command runs.
    let most: [String: Int] = [
        "disconnect": 0, "spaces": 0, "space": 1, "split": 1, "debug": 1, "goto": 1,
        "back": 0, "forward": 0, "reload": 0, "status": 0, "tabs": 0, "show": 0, "tab": 1, "close": 1,
        "pdf": args.first == "save" ? 2 : 1, "hover": 1, "fill": 2, "select": 2, "scroll": 2, "upload": 2,
        "tools": 0, "cookies": 1, "viewport": 1, "close-session": 0,
    ]
    if let most = most[command], args.count > most {
        throw AgentError.invalidParams("Unexpected argument '\(args[most])' for \(command) (options such as --session go before the command, and text with spaces needs quotes)")
    }

    switch command {
    case "connect":
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--scope":
                guard i + 1 < args.count else { throw AgentError.invalidParams("--scope requires agent, current, or all") }
                i += 1
                guard let parsed = AgentLiveScope.parseCLI(args[i]) else {
                    throw AgentError.invalidParams("Invalid --scope '\(args[i])' (expected agent, current, or all)")
                }
                params["scope"] = .string(parsed.rawValue)
            case "--space":
                guard i + 1 < args.count else { throw AgentError.invalidParams("--space requires a Space name") }
                i += 1
                params["spaceName"] = .string(args[i])
            case "--readonly", "--read-only":
                params["readOnly"] = .bool(true)
            case "--allow-eval":
                params["allowEval"] = .bool(true)
            case "--name":
                guard i + 1 < args.count else { throw AgentError.invalidParams("--name requires a value") }
                i += 1
                params["clientName"] = .string(args[i])
            case "--export":
                exportTokenShell = true
            default:
                throw AgentError.invalidParams("Unknown connect option '\(args[i])'")
            }
            i += 1
        }
        if !globals.allowFiles.isEmpty {
            // Resolve relative paths against the CLI's working directory (never Hop.app's `/`).
            let resolvedPaths = globals.allowFiles.map { raw in
                URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).standardizedFileURL.path
            }
            params["allowFiles"] = .array(resolvedPaths.map { .string($0) })
        }
        if globals.debug {
            params["debug"] = .bool(true)
        }
        if globals.timeoutExplicit {
            params["timeout"] = .double(globals.timeout)
        }
        return make("request_session", exportTokenShell: exportTokenShell, includeToken: false)

    case "disconnect":
        return make("disconnect")

    case "spaces":
        return make("spaces")

    case "space":
        params["space"] = .string(try requireArg(0, usage: "hop space <name-or-id> --live"))
        return make("space")

    case "split":
        let target = try requireArg(0, usage: "hop split <tab-id-or-url> --live")
        params["target"] = .string(target)
        params["timeout"] = .double(max(1, globals.timeout - 2))
        return make("split")

    case "debug":
        if let mode = args.first?.lowercased() {
            guard mode == "on" || mode == "off" || mode == "status" else {
                throw AgentError.invalidParams("Usage: hop debug [on|off|status] --live")
            }
            if mode == "status" {
                params["status"] = .bool(true)
            } else {
                params["enabled"] = .bool(mode == "on")
            }
        } else {
            params["status"] = .bool(true)
        }
        return make("debug")

    case "open":
        autoStart = !globals.live
        var url: String?
        var newTab = false
        for arg in args {
            if arg == "--new-tab" { newTab = true }
            else if url == nil { url = arg }
            else { throw AgentError.invalidParams("Unexpected argument '\(arg)' for open") }
        }
        guard let url else { throw AgentError.invalidParams("Usage: hop open <url> [--new-tab]") }
        params["url"] = .string(url)
        params["newTab"] = .bool(newTab)
        if globals.debug { params["debug"] = .bool(true) }
        params["timeout"] = .double(max(1, globals.timeout - 2))
        return make("open", autoStart: autoStart)

    case "goto":
        params["url"] = .string(try requireArg(0, usage: "hop goto <url>"))
        if globals.debug { params["debug"] = .bool(true) }
        params["timeout"] = .double(max(1, globals.timeout - 2))
        return make("goto")

    case "back", "forward", "reload", "status", "tabs", "show":
        params["timeout"] = .double(max(1, globals.timeout - 2))
        return make(command)

    case "tab":
        params["id"] = .string(try requireArg(0, usage: "hop tab <id>"))
        return make("tab")

    case "close":
        if let id = args.first { params["id"] = .string(id) }
        return make("close")

    case "snapshot":
        var i = 0
        while i < args.count {
            switch args[i] {
            case "-i", "--interactive": params["interactiveOnly"] = .bool(true)
            case "-c", "--compact": params["compact"] = .bool(true)
            case "--selector":
                guard i + 1 < args.count else { throw AgentError.invalidParams("--selector requires a value") }
                i += 1; params["selector"] = .string(args[i])
            case "--depth":
                guard i + 1 < args.count, let n = Int(args[i + 1]) else { throw AgentError.invalidParams("--depth requires an integer") }
                i += 1; params["maxDepth"] = .int(n)
            case "--max-chars":
                guard i + 1 < args.count, let n = Int(args[i + 1]) else { throw AgentError.invalidParams("--max-chars requires an integer") }
                i += 1; params["maxChars"] = .int(n)
            default:
                throw AgentError.invalidParams("Unknown snapshot option '\(args[i])'")
            }
            i += 1
        }
        return make("snapshot")

    case "text":
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--reader": params["reader"] = .bool(true)
            case "--selector":
                guard i + 1 < args.count else { throw AgentError.invalidParams("--selector requires a value") }
                i += 1; params["selector"] = .string(args[i])
            case "--max-chars":
                guard i + 1 < args.count, let n = Int(args[i + 1]) else { throw AgentError.invalidParams("--max-chars requires an integer") }
                i += 1; params["maxChars"] = .int(n)
            default:
                throw AgentError.invalidParams("Unknown text option '\(args[i])'")
            }
            i += 1
        }
        return make("text")

    case "screenshot":
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--full": params["fullPage"] = .bool(true)
            case "--retina": params["retina"] = .bool(true)
            case "--element":
                guard i + 1 < args.count else { throw AgentError.invalidParams("--element requires a target") }
                i += 1; params["element"] = .string(args[i])
            default:
                if params["path"] == nil {
                    let absPath = URL(fileURLWithPath: (args[i] as NSString).expandingTildeInPath).path
                    params["path"] = .string(absPath)
                } else {
                    throw AgentError.invalidParams("Unexpected screenshot argument '\(args[i])'")
                }
            }
            i += 1
        }
        return make("screenshot")

    case "pdf":
        let mode = args.first ?? "text"
        params["mode"] = .string(mode)
        if mode == "save" {
            let raw = try requireArg(1, usage: "hop pdf save <path.pdf>")
            params["path"] = .string(URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).path)
        }
        return make("pdf")

    case "click":
        var target: String?
        for arg in args {
            switch arg {
            case "--double": params["clickCount"] = .int(2)
            case "--right": params["button"] = .string("right")
            case "--middle": params["button"] = .string("middle")
            case "--trusted": params["trusted"] = .bool(true)
            default:
                if target == nil { target = arg }
                else { throw AgentError.invalidParams("Unexpected click argument '\(arg)'") }
            }
        }
        guard let target else { throw AgentError.invalidParams("Usage: hop click <@ref|css> [--double|--right|--trusted]") }
        params["target"] = .string(target)
        return make("click")

    case "hover":
        params["target"] = .string(try requireArg(0, usage: "hop hover <@ref|css>"))
        return make("hover")

    case "fill":
        params["target"] = .string(try requireArg(0, usage: "hop fill <@ref|css> <value>"))
        params["value"] = .string(try requireArg(1, usage: "hop fill <@ref|css> <value>"))
        return make("fill")

    case "type":
        guard !args.isEmpty else { throw AgentError.invalidParams("Usage: hop type <text>") }
        params["text"] = .string(args.joined(separator: " "))
        return make("type")

    case "press":
        var key: String?
        var trusted = false
        for arg in args {
            if arg == "--trusted" {
                trusted = true
            } else if key == nil {
                key = arg
            } else {
                throw AgentError.invalidParams("Usage: hop press <key> [--trusted]")
            }
        }
        guard let key else { throw AgentError.invalidParams("Usage: hop press <key> [--trusted]") }
        params["key"] = .string(key)
        if trusted { params["trusted"] = .bool(true) }
        return make("press")

    case "select":
        params["target"] = .string(try requireArg(0, usage: "hop select <@ref|css> <value>"))
        params["value"] = .string(try requireArg(1, usage: "hop select <@ref|css> <value>"))
        return make("select")

    case "check":
        var target: String?
        var checked = true
        for arg in args {
            if arg == "--off" { checked = false }
            else if target == nil { target = arg }
            else { throw AgentError.invalidParams("Unexpected check argument '\(arg)'") }
        }
        guard let target else { throw AgentError.invalidParams("Usage: hop check <@ref|css> [--off]") }
        params["target"] = .string(target)
        params["checked"] = .bool(checked)
        return make("check")

    case "scroll":
        let first = try requireArg(0, usage: "hop scroll <up|down|left|right|top|bottom|to <@ref|css>> [px]")
        if first == "to" {
            params["target"] = .string(try requireArg(1, usage: "hop scroll to <@ref|css>"))
        } else {
            params["direction"] = .string(first)
            if args.count > 1 {
                guard let px = Int(args[1]) else { throw AgentError.invalidParams("Unexpected argument '\(args[1])' for scroll (expected pixels)") }
                params["amount"] = .int(px)
            }
        }
        return make("scroll")

    case "upload":
        params["target"] = .string(try requireArg(0, usage: "hop upload <@ref|css> <file>"))
        let rawPath = try requireArg(1, usage: "hop upload <@ref|css> <file>")
        params["path"] = .string(URL(fileURLWithPath: (rawPath as NSString).expandingTildeInPath).path)
        return make("upload")

    case "dialog":
        if args.first == "--clear" {
            guard args.count == 1 else { throw AgentError.invalidParams("Unexpected argument '\(args[1])' for dialog --clear") }
            params["clear"] = .bool(true)
        } else if let action = args.first {
            params["action"] = .string(action)
            if args.count > 1 { params["text"] = .string(args.dropFirst().joined(separator: " ")) }
        }
        return make("dialog")

    case "wait":
        var kind = "load"
        var value: String?
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--load": kind = "load"
            case "--idle": kind = "idle"
            case "--selector":
                guard i + 1 < args.count else { throw AgentError.invalidParams("--selector requires a value") }
                i += 1; kind = "selector"; value = args[i]
            case "--text":
                guard i + 1 < args.count else { throw AgentError.invalidParams("--text requires a value") }
                i += 1; kind = "text"; value = args[i]
            case "--url":
                guard i + 1 < args.count else { throw AgentError.invalidParams("--url requires a pattern") }
                i += 1; kind = "url"; value = args[i]
            case "--ms":
                guard i + 1 < args.count else { throw AgentError.invalidParams("--ms requires milliseconds") }
                i += 1; kind = "ms"; value = args[i]
            default:
                throw AgentError.invalidParams("Unknown wait option '\(args[i])'")
            }
            i += 1
        }
        params["kind"] = .string(kind)
        if let value { params["value"] = .string(value) }
        params["timeout"] = .double(max(1, globals.timeout - 2))
        return make("wait")

    case "console":
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--clear": params["clear"] = .bool(true)
            case "--level":
                guard i + 1 < args.count else { throw AgentError.invalidParams("--level requires a value") }
                i += 1; params["level"] = .string(args[i])
            default:
                throw AgentError.invalidParams("Unknown console option '\(args[i])'")
            }
            i += 1
        }
        return make("console")

    case "network":
        for arg in args {
            switch arg {
            case "--failed": params["failedOnly"] = .bool(true)
            case "--clear": params["clear"] = .bool(true)
            default: throw AgentError.invalidParams("Unknown network option '\(arg)'")
            }
        }
        return make("network")

    case "eval":
        guard !args.isEmpty else { throw AgentError.invalidParams("Usage: hop eval <expression>") }
        params["expression"] = .string(args.joined(separator: " "))
        params["timeout"] = .double(max(1, globals.timeout - 2))
        return make("eval")

    case "tools":
        return make("list_tools")

    case "call":
        let toolName = try requireArg(0, usage: "hop call <tool-name> [json-args]")
        params["name"] = .string(toolName)
        params["timeout"] = .double(max(1, globals.timeout - 2))
        if args.count > 1 {
            let rawJSON = args.dropFirst().joined(separator: " ")
            guard let data = rawJSON.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(JSONValue.self, from: data),
                  case .object = decoded else {
                throw AgentError.invalidParams("Tool arguments must be a valid JSON object (e.g. '{\"query\":\"hop\"}')")
            }
            params["arguments"] = decoded
        }
        return make("call_tool")

    case "cookies":
        let action = (args.first ?? "list").lowercased()
        guard action == "list" || action == "clear" else {
            throw AgentError.invalidParams("Unknown cookies action '\(action)' (expected list or clear)")
        }
        params["action"] = .string(action)
        return make("cookies")

    case "viewport":
        let raw = try requireArg(0, usage: "hop viewport <WxH>")
        guard let vp = ViewportSize.parse(raw) else {
            throw AgentError.invalidParams("Invalid viewport '\(raw)' (expected WxH like 390x844)")
        }
        params["width"] = .int(vp.width)
        params["height"] = .int(vp.height)
        return make("viewport")

    case "close-session":
        return make(globals.live ? "disconnect" : "close_session")

    default:
        throw AgentError.invalidParams("Unknown command '\(command)'. Run 'hop help' for usage.")
    }
}

private nonisolated func printFormatted(command: String, response: AgentResponse, asJSON: Bool, exportTokenShell: Bool = false) {
    if asJSON {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(response), let text = String(data: data, encoding: .utf8) {
            print(text)
        }
        return
    }

    guard let result = response.result else {
        print("ok")
        return
    }

    switch command {
    case "connect":
        let token = result["token"]?.stringValue ?? ""
        if exportTokenShell {
            let escaped = token.replacingOccurrences(of: "'", with: "'\\''")
            print("export HOP_AGENT_TOKEN='\(escaped)'")
            return
        }
        let scope = result["scope"]?.stringValue ?? ""
        let space = result["spaceName"]?.stringValue.map { " (\($0))" } ?? ""
        let mode = result["readOnly"]?.boolValue == true ? " read-only" : ""
        print("Connected to live Hop [\(scope)\(space)\(mode)]")
        print("export HOP_AGENT_TOKEN='\(token)'")

    case "disconnect":
        print("disconnected")

    case "spaces":
        let spaces = result["spaces"]?.arrayValue ?? []
        if spaces.isEmpty {
            print("(no spaces)")
        } else {
            for s in spaces {
                let marker = s["active"]?.boolValue == true ? "*" : " "
                let id = s["id"]?.stringValue ?? ""
                let name = s["name"]?.stringValue ?? ""
                let count = s["tabCount"]?.intValue ?? 0
                print("\(marker) \(id)  \(name)  (\(count) tabs)")
            }
        }

    case "space":
        let name = result["name"]?.stringValue ?? ""
        let id = result["id"]?.stringValue ?? ""
        print("space \(name) (\(id))")

    case "split":
        let tab = result["tab"]
        let id = tab?["id"]?.stringValue ?? ""
        let title = tab?["title"]?.stringValue ?? ""
        let url = tab?["url"]?.stringValue ?? ""
        print("split \(id) \(title.isEmpty ? url : "\(title) — \(url)")")

    case "debug":
        let enabled = result["debug"]?.boolValue == true
        let allowed = result["allowed"]?.boolValue ?? true
        if let note = result["note"]?.stringValue, !note.isEmpty {
            print("debug \(enabled ? "on" : "off") (\(note))")
        } else if !allowed && !enabled {
            print("debug off (not enabled for this live session; reconnect with --debug)")
        } else {
            print("debug \(enabled ? "on" : "off")")
        }

    case "open", "goto":
        let tab = result["tab"]
        let id = tab?["id"]?.stringValue ?? ""
        let title = tab?["title"]?.stringValue ?? ""
        let url = tab?["url"]?.stringValue ?? ""
        let status = result["status"]?.intValue.map { " [\($0)]" } ?? ""
        print("\(id)\(status) \(title.isEmpty ? url : "\(title) — \(url)")")

    case "tabs":
        let tabs = result["tabs"]?.arrayValue ?? []
        if tabs.isEmpty {
            print("(no tabs)")
        } else {
            for t in tabs {
                let marker = t["active"]?.boolValue == true ? "*" : " "
                let id = t["id"]?.stringValue ?? ""
                let title = t["title"]?.stringValue ?? ""
                let url = t["url"]?.stringValue ?? ""
                let loading = t["isLoading"]?.boolValue == true ? " [loading]" : ""
                print("\(marker) \(id)  \(title.isEmpty ? "(untitled)" : title)  \(url)\(loading)")
            }
        }

    case "snapshot":
        let title = result["title"]?.stringValue ?? ""
        let url = result["url"]?.stringValue ?? ""
        let tree = result["tree"]?.stringValue ?? ""
        print("# \(title.isEmpty ? "(untitled)" : title) — \(url)")
        if !tree.isEmpty { print(tree) }

    case "text":
        print(result["text"]?.stringValue ?? "")

    case "screenshot":
        let path = result["path"]?.stringValue ?? ""
        let w = result["width"]?.intValue ?? 0
        let h = result["height"]?.intValue ?? 0
        print("\(path) (\(w)x\(h))")

    case "pdf":
        if let path = result["path"]?.stringValue {
            print(path)
        } else if let text = result["text"]?.stringValue {
            print(text)
        } else if let outline = result["outline"]?.arrayValue {
            if outline.isEmpty {
                print("(no PDF outline)")
            } else {
                func printOutline(_ items: [JSONValue], depth: Int) {
                    let indent = String(repeating: "  ", count: min(depth, 10))
                    for item in items {
                        let rawTitle = item["title"]?.stringValue ?? ""
                        let title = rawTitle.isEmpty ? "(untitled)" : rawTitle
                        let page = item["page"]?.intValue.map { " (p.\($0))" } ?? ""
                        print("\(indent)- \(title)\(page)")
                        if let children = item["children"]?.arrayValue, !children.isEmpty {
                            printOutline(children, depth: depth + 1)
                        }
                    }
                }
                printOutline(outline, depth: 0)
            }
        } else if let fields = result["fields"]?.arrayValue {
            if fields.isEmpty {
                print("(no PDF form fields)")
            } else {
                for f in fields {
                    let page = f["page"]?.intValue ?? 0
                    let name = f["name"]?.stringValue ?? ""
                    let val = f["value"]?.stringValue ?? ""
                    print("p.\(page)  \(name.isEmpty ? "(unnamed)" : name)\(val.isEmpty ? "" : " = \(val)")")
                }
            }
        } else {
            print(result.prettyString())
        }

    case "console":
        let entries = result["entries"]?.arrayValue ?? []
        if entries.isEmpty {
            print("(no console messages)")
        } else {
            for e in entries {
                let lvl = (e["level"]?.stringValue ?? "log").uppercased()
                let txt = e["text"]?.stringValue ?? ""
                print("[\(lvl)] \(txt)")
            }
        }

    case "network":
        let entries = result["entries"]?.arrayValue ?? []
        if entries.isEmpty {
            print("(no network requests)")
        } else {
            for e in entries {
                let method = e["method"]?.stringValue ?? "GET"
                let status = e["status"]?.intValue.map(String.init) ?? (e["error"]?.stringValue ?? "ERR")
                let ms = e["durationMs"]?.intValue ?? 0
                let url = e["url"]?.stringValue ?? ""
                print("\(method) \(status) \(ms)ms \(url)")
            }
        }

    case "eval":
        print((result["value"] ?? .null).compactString())

    case "tools":
        let tools = result["tools"]?.arrayValue ?? []
        if tools.isEmpty {
            print("(no WebMCP tools)")
        } else {
            for t in tools {
                let name = t["name"]?.stringValue ?? ""
                let kind = t["kind"]?.stringValue ?? ""
                let desc = t["description"]?.stringValue ?? ""
                print("\(name) [\(kind)]\(desc.isEmpty ? "" : " — \(desc)")")
            }
        }

    case "call":
        print((result["result"] ?? result).prettyString())

    case "dialog":
        if let cleared = result["cleared"]?.intValue {
            print("cleared \(cleared) dialog(s)")
        } else if let armed = result["armed"]?.stringValue {
            print("armed next dialog: \(armed)")
        } else {
            let dialogs = result["dialogs"]?.arrayValue ?? []
            if dialogs.isEmpty {
                print("(no dialogs)")
            } else {
                for d in dialogs {
                    print("[\(d["kind"]?.stringValue ?? "dialog") -> \(d["handled"]?.stringValue ?? "")] \(d["message"]?.stringValue ?? "")")
                }
            }
        }

    case "cookies":
        if let cleared = result["cleared"]?.intValue {
            print("cleared \(cleared) cookie(s)")
        } else {
            let cookies = result["cookies"]?.arrayValue ?? []
            if cookies.isEmpty {
                print("(no cookies)")
            } else {
                for c in cookies {
                    let name = c["name"]?.stringValue ?? ""
                    let domain = c["domain"]?.stringValue ?? ""
                    let path = c["path"]?.stringValue ?? "/"
                    var flags: [String] = []
                    if c["secure"]?.boolValue == true { flags.append("secure") }
                    if c["httpOnly"]?.boolValue == true { flags.append("httpOnly") }
                    let flagPart = flags.isEmpty ? "" : " [\(flags.joined(separator: ", "))]"
                    print("\(name)  \(domain)\(path)\(flagPart)")
                }
            }
        }

    case "show":
        if let tabId = result["tabId"]?.stringValue {
            let space = result["spaceName"]?.stringValue.map { " in \($0)" } ?? ""
            print("shown tab \(tabId)\(space)")
        } else {
            print("shown headless window")
        }

    case "status":
        print(result.prettyString())

    default:
        print("ok")
    }
}

// MARK: - Main Entrypoint

private func runMain() -> Int32 {
    Darwin.signal(SIGPIPE, SIG_IGN)

    let rawArgs = Array(CommandLine.arguments.dropFirst())
    let globals: CLIGlobalOptions
    let command: String
    let cmdArgs: [String]
    do {
        (globals, command, cmdArgs) = try AgentCLIParser.parse(rawArgs)
    } catch let err as AgentError {
        printError(err.message)
        return 2
    } catch {
        printError(error.localizedDescription)
        return 2
    }

    if command == "help" || command == "-h" || command == "--help" {
        printUsage()
        return 0
    }

    if command == "skill" {
        do {
            try runSkillCommand(cmdArgs)
            return 0
        } catch let err as AgentError {
            printError(err.message)
            return 1
        } catch {
            printError(error.localizedDescription)
            return 1
        }
    }

    if command == "sessions" {
        let active = AgentSocketProbe.activeSessions()
        if globals.json {
            let val: JSONValue = .object(["sessions": .array(active.map { .string($0) })])
            print(val.prettyString())
        } else if active.isEmpty {
            print("(no active headless sessions)")
        } else {
            for s in active { print(s) }
        }
        return 0
    }

    if command == "daemon" {
        return runDaemon(globals: globals)
    }

    if command == "mcp" {
        return runMCPCommand(globals: globals, args: cmdArgs)
    }

    let liveOnlyCommands: Set<String> = ["connect", "disconnect", "spaces", "space", "split", "debug"]
    var effectiveGlobals = globals
    var effectiveArgs = cmdArgs

    if liveOnlyCommands.contains(command) {
        if effectiveGlobals.sessionExplicit && !effectiveGlobals.live {
            printError("Command '\(command)' targets live Hop.app (--live) and cannot be combined with --session.")
            return 2
        }
        effectiveGlobals.live = true
    }

    if command == "close-session", !effectiveGlobals.live, let explicitName = cmdArgs.first {
        effectiveGlobals.session = explicitName
        effectiveArgs = Array(cmdArgs.dropFirst())
    }

    do {
        // Reject session-startup/policy flags passed to commands that never start a session
        // so callers never believe a domain/eval/file restriction is active when it isn't.
        if effectiveGlobals.live {
            let badLiveFlags = command == "connect"
                ? effectiveGlobals.headlessOnlyLiveFlagNames
                : effectiveGlobals.sessionStartupFlagNames
            if !badLiveFlags.isEmpty {
                throw AgentError.invalidParams(
                    "Options \(badLiveFlags.joined(separator: ", ")) cannot be used with 'hop \(command) --live'" +
                    (command == "connect" ? " (configure live restrictions in Hop Settings → Agents and the consent prompt)" : " (pass --allow-file to 'hop connect --live' when starting the session)")
                )
            }
        } else if command != "open" && effectiveGlobals.hasSessionStartupFlags {
            throw AgentError.invalidParams(
                "Session startup options (\(effectiveGlobals.sessionStartupFlagNames.joined(separator: ", "))) only apply when starting a new session with 'hop open' (or 'hop mcp')"
            )
        }

        let socketURL = try effectiveGlobals.socketURL()
        let built = try buildRequest(command: command, args: effectiveArgs, globals: effectiveGlobals)

        if effectiveGlobals.live {
            if !AgentSocketProbe.isListening(at: socketURL) {
                throw AgentError.notFound("Live Hop agent server is not running. Open Hop and enable Settings → Agents → Allow local AI agents to control Hop.")
            }
        } else if built.autoStart {
            try ensureDaemonRunning(globals: effectiveGlobals, socketURL: socketURL)
        } else if !AgentSocketProbe.isListening(at: socketURL) {
            if command == "close-session" {
                print("session '\(effectiveGlobals.session)' is not running")
                return 0
            }
            throw AgentError.notFound("Session '\(effectiveGlobals.session)' is not running. Start one with: hop open <url>")
        }

        let client = AgentSocketClient(socketURL: socketURL)
        let requestTimeout: TimeInterval
        if command == "connect" {
            requestTimeout = effectiveGlobals.timeoutExplicit ? max(10.0, effectiveGlobals.timeout + 5.0) : 70.0
        } else {
            requestTimeout = effectiveGlobals.timeout
        }
        let response = try client.send(built.request, timeout: requestTimeout)
        if !response.ok {
            if effectiveGlobals.json {
                printFormatted(command: command, response: response, asJSON: true)
            } else {
                let code = response.error?.code ?? "error"
                let msg = response.error?.message ?? "Request failed"
                printError("[\(code)] \(msg)")
            }
            return 1
        }
        printFormatted(command: command, response: response, asJSON: effectiveGlobals.json, exportTokenShell: built.exportTokenShell)
        return 0
    } catch let err as AgentError {
        if effectiveGlobals.json {
            let resp = AgentResponse.failure(id: "", error: err)
            printFormatted(command: command, response: resp, asJSON: true)
        } else {
            printError("[\(err.code)] \(err.message)")
        }
        return 1
    } catch {
        printError(error.localizedDescription)
        return 1
    }
}

exit(runMain())
