import Darwin
import Foundation
import Testing
@testable import HopAgent

@Suite("CLI Parser, Scopes & Lock")
nonisolated struct CLIUnitTests {
    @Test func emptyArgsDefaultToHelp() throws {
        let (globals, cmd, args) = try AgentCLIParser.parse([])
        #expect(cmd == "help")
        #expect(args.isEmpty)
        #expect(globals.session == "default")
        #expect(!globals.sessionExplicit)
        #expect(globals.allowEval)
    }

    @Test func doubleDashTerminatorPreservesLiteralArguments() throws {
        let (_, cmdBefore, argsBefore) = try AgentCLIParser.parse(["--json", "--", "open", "--no-eval"])
        #expect(cmdBefore == "open")
        #expect(argsBefore == ["--no-eval"])

        let (globalsAfter, cmdAfter, argsAfter) = try AgentCLIParser.parse(["open", "--", "--json", "--headed"])
        #expect(cmdAfter == "open")
        #expect(!globalsAfter.json)
        #expect(!globalsAfter.headed)
        #expect(argsAfter == ["--json", "--headed"])
    }

    @Test func freeTextCommandsDoNotSwallowTrailingGlobalFlags() throws {
        for cmd in ["type", "fill", "eval", "press", "dialog", "select", "call"] {
            let (globals, parsed, args) = try AgentCLIParser.parse([cmd, "--json", "--live", "--timeout", "5"])
            #expect(parsed == cmd)
            #expect(!globals.json)
            #expect(!globals.live)
            #expect(!globals.timeoutExplicit)
            #expect(args == ["--json", "--live", "--timeout", "5"])
        }
    }

    @Test func startupFlagParsingAndDaemonArguments() throws {
        let (globals, cmd, args) = try AgentCLIParser.parse([
            "open", "https://example.com",
            "--session", "work",
            "--socket", "/tmp/custom.sock",
            "--viewport", "1440x900",
            "--headed",
            "--allow-file", "/tmp/a",
            "--allow-domain", "example.com",
            "--deny-domain", "ads.example.com",
            "--no-eval",
            "--idle-timeout", "120",
            "--timeout", "15",
            "--tab", "t1",
            "--debug",
            "--json",
        ])
        #expect(cmd == "open")
        #expect(args == ["https://example.com"])
        #expect(globals.session == "work")
        #expect(globals.sessionExplicit)
        #expect(globals.socketOverride == "/tmp/custom.sock")
        #expect(globals.viewport == ViewportSize(width: 1440, height: 900))
        #expect(globals.headed)
        #expect(globals.allowFiles == ["/tmp/a"])
        #expect(globals.allowDomains == ["example.com"])
        #expect(globals.denyDomains == ["ads.example.com"])
        #expect(!globals.allowEval)
        #expect(globals.idleTimeout == 120)
        #expect(globals.idleTimeoutExplicit)
        #expect(globals.timeout == 15)
        #expect(globals.timeoutExplicit)
        #expect(globals.tab == "t1")
        #expect(globals.debug)
        #expect(globals.json)
        #expect(globals.hasSessionStartupFlags)
        #expect(globals.sessionPolicyFlagNames == ["--allow-file", "--allow-domain", "--deny-domain", "--no-eval"])
        #expect(globals.headlessOnlyLiveFlagNames == ["--allow-domain", "--deny-domain", "--no-eval", "--headed", "--viewport", "--idle-timeout"])

        let daemonArgs = globals.daemonArguments(socketURL: URL(fileURLWithPath: "/tmp/custom.sock"))
        #expect(daemonArgs.contains("--headed"))
        #expect(daemonArgs.contains("1440x900"))
        #expect(daemonArgs.contains("--no-eval"))
        #expect(daemonArgs.contains("--allow-file"))
        #expect(daemonArgs.contains("/tmp/a"))
        #expect(daemonArgs.contains("--allow-domain"))
        #expect(daemonArgs.contains("example.com"))
        #expect(daemonArgs.contains("--deny-domain"))
        #expect(daemonArgs.contains("ads.example.com"))
    }

    @Test func invalidGlobalOptionsAndBoundsThrow() {
        #expect(throws: AgentError.self) { _ = try AgentCLIParser.parse(["--unknown-flag", "status"]) }
        #expect(throws: AgentError.self) { _ = try AgentCLIParser.parse(["--session"]) }
        #expect(throws: AgentError.self) { _ = try AgentCLIParser.parse(["--viewport", "not-a-size", "open", "https://example.com"]) }
        #expect(throws: AgentError.self) { _ = try AgentCLIParser.parse(["--viewport", "50x50", "open", "https://example.com"]) }
        #expect(throws: AgentError.self) { _ = try AgentCLIParser.parse(["--timeout", "0.1", "status"]) }
        #expect(throws: AgentError.self) { _ = try AgentCLIParser.parse(["--timeout", "999", "status"]) }
        #expect(throws: AgentError.self) { _ = try AgentCLIParser.parse(["--timeout", "nan", "status"]) }
        #expect(throws: AgentError.self) { _ = try AgentCLIParser.parse(["--idle-timeout", "-1", "open", "https://example.com"]) }
        #expect(throws: AgentError.self) { _ = try AgentCLIParser.parse(["--idle-timeout", "99999", "open", "https://example.com"]) }
    }

    @Test func liveScopeParsingHandlesAliasesAndRejectsUnknown() {
        #expect(AgentLiveScope.parseCLI("agent") == .agentSpace)
        #expect(AgentLiveScope.parseCLI("  AGENT_SPACE ") == .agentSpace)
        #expect(AgentLiveScope.parseCLI("agentspace") == .agentSpace)
        #expect(AgentLiveScope.parseCLI("current") == .currentSpace)
        #expect(AgentLiveScope.parseCLI("space") == .currentSpace)
        #expect(AgentLiveScope.parseCLI("current_space") == .currentSpace)
        #expect(AgentLiveScope.parseCLI("all") == .allSpaces)
        #expect(AgentLiveScope.parseCLI("all_spaces") == .allSpaces)
        #expect(AgentLiveScope.parseCLI("allspaces") == .allSpaces)
        #expect(AgentLiveScope.parseCLI("private") == nil)
        #expect(AgentLiveScope.parseCLI("") == nil)
    }

    @Test func advisoryFileLockEnforcesExclusivityAndReleasesCleanly() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hop-lock-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let lockURL = dir.appendingPathComponent("test.lock")

        let first = try #require(try AdvisoryFileLock.acquire(at: lockURL, nonBlocking: true))
        // A second non-blocking acquire must fail while held.
        let contended = try AdvisoryFileLock.acquire(at: lockURL, nonBlocking: true)
        #expect(contended == nil)

        // Unlocking lets another acquirer succeed immediately.
        first.unlock()
        let second = try #require(try AdvisoryFileLock.acquire(at: lockURL, nonBlocking: true))
        second.unlock()
    }
}

/// End-to-end subprocess tests exercising the compiled `hop-cli` binary against a
/// local loopback HTTP server and an isolated temporary Unix domain socket.
@Suite("hop-cli End-to-End", .serialized)
nonisolated struct HopCLIEndToEndTests {
    private struct CLIResult {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    private final class LoopbackHTTPServer: @unchecked Sendable {
        let port: UInt16
        private let listenFD: Int32
        private let queue = DispatchQueue(label: "sh.amr.hop.cli.http", attributes: .concurrent)
        private let lock = NSLock()
        private var source: DispatchSourceRead?

        init() throws {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw AgentError.internalError("socket() failed") }
            var one: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            let flags = fcntl(fd, F_GETFL, 0)
            if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

            let bindRC = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindRC == 0, Darwin.listen(fd, 16) == 0 else {
                Darwin.close(fd)
                throw AgentError.internalError("bind/listen failed")
            }

            var bound = sockaddr_in()
            var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameRC = withUnsafeMutablePointer(to: &bound) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &boundLen)
                }
            }
            guard nameRC == 0 else {
                Darwin.close(fd)
                throw AgentError.internalError("getsockname failed")
            }
            self.port = UInt16(bigEndian: bound.sin_port)
            self.listenFD = fd

            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            src.setEventHandler { [weak self] in self?.acceptAll() }
            // DispatchSource only invokes the cancel handler after all event handlers finish,
            // preventing any close/FD-reuse race with `accept`.
            src.setCancelHandler { Darwin.close(fd) }
            self.source = src
            src.resume()
        }

        deinit { stop() }

        private func acceptAll() {
            while true {
                let client = Darwin.accept(listenFD, nil, nil)
                if client < 0 { break }
                let cflags = fcntl(client, F_GETFL, 0)
                if cflags >= 0 { _ = fcntl(client, F_SETFL, cflags & ~O_NONBLOCK) }
                var one: Int32 = 1
                _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                queue.async { Self.handle(client) }
            }
        }

        private static func handle(_ fd: Int32) {
            defer { Darwin.close(fd) }
            var buf = [UInt8](repeating: 0, count: 4096)
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 2000) > 0 else { return }
            let n = Darwin.read(fd, &buf, buf.count)
            guard n > 0 else { return }
            let req = String(decoding: buf[0..<n], as: UTF8.self)
            let path = req.split(separator: " ").dropFirst().first.map(String.init) ?? "/"

            let body: String
            let contentType: String
            if path == "/page2" {
                contentType = "text/html; charset=utf-8"
                body = "<!doctype html><html><head><title>Second Page</title></head><body><h1>Page Two</h1></body></html>"
            } else {
                contentType = "text/html; charset=utf-8"
                body = """
                <!doctype html><html><head><title>CLI Test</title></head><body>
                  <h1>Welcome Hop CLI</h1>
                  <input id="name" aria-label="Name" type="text">
                  <button id="go" onclick="document.getElementById('out').textContent = 'Hello ' + document.getElementById('name').value">Greet</button>
                  <p id="out">waiting</p>
                  <a href="/page2">Next</a>
                </body></html>
                """
            }
            let bodyData = Data(body.utf8)
            let header = "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
            var response = Data(header.utf8)
            response.append(bodyData)
            response.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var sent = 0
                while sent < raw.count {
                    let w = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                    if w <= 0 { break }
                    sent += w
                }
            }
        }

        func stop() {
            let src = lock.withLock { () -> DispatchSourceRead? in
                let s = source
                source = nil
                return s
            }
            src?.cancel()
        }
    }

    private final class BundleAnchor {}

    private static func cliBinaryURL() throws -> URL {
        // Walk upward from the loaded test image (`dladdr`) so we locate `hop-cli`
        // reliably under both SwiftPM (`.build/<triple>/debug/hop-cli`) and Swift Build
        // (`.build/out/Products/Debug/hop-cli`).
        var candidates: [URL] = []
        var info = Dl_info()
        let sym = Unmanaged.passUnretained(BundleAnchor.self as AnyObject).toOpaque()
        if dladdr(sym, &info) != 0, let fname = info.dli_fname {
            var dir = URL(fileURLWithPath: String(cString: fname)).deletingLastPathComponent()
            for _ in 0..<5 {
                candidates.append(dir.appendingPathComponent("hop-cli"))
                dir.deleteLastPathComponent()
            }
        }
        for bundle in Bundle.allBundles where bundle.bundleURL.pathExtension == "xctest" {
            candidates.append(bundle.bundleURL.deletingLastPathComponent().appendingPathComponent("hop-cli"))
        }
        candidates.append(URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("hop-cli"))
        for url in candidates where FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
        throw AgentError.notFound("Could not find built hop-cli binary in \(candidates.map(\.path))")
    }

    private static func makeTempSocketDir() throws -> (dir: URL, socket: URL) {
        let dir = URL(fileURLWithPath: "/tmp/ha-cli-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return (dir, dir.appendingPathComponent("s.sock"))
    }

    private static func runCLI(
        _ args: [String],
        env: [String: String] = [:],
        stdinData: Data? = nil,
        timeoutSeconds: Double = 20.0
    ) throws -> CLIResult {
        let bin = try cliBinaryURL()
        let proc = Process()
        proc.executableURL = bin
        proc.arguments = args
        var mergedEnv = ProcessInfo.processInfo.environment
        mergedEnv.removeValue(forKey: "HOP_AGENT_SOCKET")
        mergedEnv.removeValue(forKey: "HOP_AGENT_TOKEN")
        for (k, v) in env { mergedEnv[k] = v }
        proc.environment = mergedEnv

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let inPipe = Pipe()
        proc.standardInput = stdinData != nil ? inPipe : FileHandle.nullDevice

        final class DataBox: @unchecked Sendable {
            private let lock = NSLock()
            private var storage = Data()
            func set(_ data: Data) { lock.withLock { storage = data } }
            func get() -> Data { lock.withLock { storage } }
        }
        let outBox = DataBox()
        let errBox = DataBox()
        let readGroup = DispatchGroup()

        try proc.run()

        if let stdinData {
            inPipe.fileHandleForWriting.write(stdinData)
            try? inPipe.fileHandleForWriting.close()
        }

        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.set(outPipe.fileHandleForReading.readDataToEndOfFile())
            readGroup.leave()
        }
        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.set(errPipe.fileHandleForReading.readDataToEndOfFile())
            readGroup.leave()
        }

        let deadline = ContinuousClock.now + .milliseconds(Int(timeoutSeconds * 1000))
        while proc.isRunning, ContinuousClock.now < deadline {
            usleep(20_000)
        }
        if proc.isRunning {
            proc.terminate()
            let killDeadline = ContinuousClock.now + .seconds(2)
            while proc.isRunning, ContinuousClock.now < killDeadline {
                usleep(20_000)
            }
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
            proc.waitUntilExit()
            throw AgentError.timeout("hop-cli \(args.joined(separator: " ")) timed out after \(timeoutSeconds)s")
        }
        proc.waitUntilExit()
        _ = readGroup.wait(timeout: .now() + .seconds(5))

        return CLIResult(
            status: proc.terminationStatus,
            stdout: String(decoding: outBox.get(), as: UTF8.self),
            stderr: String(decoding: errBox.get(), as: UTF8.self)
        )
    }

    @Test func helpAndInvalidFlagsReturnExpectedExitCodes() throws {
        let help = try Self.runCLI(["help"])
        #expect(help.status == 0)
        #expect(help.stdout.contains("Hop Browser Agent CLI"))

        let badFlag = try Self.runCLI(["--not-a-real-flag", "status"])
        #expect(badFlag.status == 2)
        #expect(badFlag.stderr.contains("Unknown global option"))

        let liveMismatch = try Self.runCLI(["--live", "--no-eval", "open", "https://example.com"])
        #expect(liveMismatch.status == 1)
        #expect(liveMismatch.stderr.contains("--no-eval"))
    }

    @Test func headlessLifecycleInteractionScreenshotAndCleanShutdown() throws {
        let server = try LoopbackHTTPServer()
        defer { server.stop() }
        let (dir, socket) = try Self.makeTempSocketDir()
        defer {
            _ = try? Self.runCLI(["--socket", socket.path, "close-session"], timeoutSeconds: 8)
            try? FileManager.default.removeItem(at: dir)
        }

        let baseURL = "http://127.0.0.1:\(server.port)/"
        let open = try Self.runCLI(["--socket", socket.path, "--idle-timeout", "30", "--json", "open", baseURL])
        #expect(open.status == 0, "stderr: \(open.stderr)")
        #expect(open.stdout.contains("\"ok\" : true"))

        let status = try Self.runCLI(["--socket", socket.path, "--json", "status"])
        #expect(status.status == 0)
        #expect(status.stdout.contains("127.0.0.1:\(server.port)"))

        let snap = try Self.runCLI(["--socket", socket.path, "snapshot", "-i"])
        #expect(snap.status == 0)
        #expect(snap.stdout.contains("Greet"))

        let fill = try Self.runCLI(["--socket", socket.path, "fill", "#name", "Ada"])
        #expect(fill.status == 0)

        let click = try Self.runCLI(["--socket", socket.path, "click", "#go"])
        #expect(click.status == 0)

        let text = try Self.runCLI(["--socket", socket.path, "text", "--selector", "#out"])
        #expect(text.status == 0)
        #expect(text.stdout.contains("Hello Ada"))

        let eval = try Self.runCLI(["--socket", socket.path, "--json", "eval", "2 + 3"])
        #expect(eval.status == 0)
        #expect(eval.stdout.contains("5"))

        let cookies = try Self.runCLI(["--socket", socket.path, "cookies", "list"])
        #expect(cookies.status == 0)

        let shotPath = dir.appendingPathComponent("shot.png").path
        let shot = try Self.runCLI(["--socket", socket.path, "screenshot", shotPath])
        #expect(shot.status == 0, "stderr: \(shot.stderr)")
        let pngData = try Data(contentsOf: URL(fileURLWithPath: shotPath))
        #expect(pngData.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))

        let close = try Self.runCLI(["--socket", socket.path, "close-session"])
        #expect(close.status == 0)

        // Daemon shuts down asynchronously right after writing the close-session response.
        let shutdownDeadline = ContinuousClock.now + .seconds(5)
        while AgentSocketProbe.isListening(at: socket), ContinuousClock.now < shutdownDeadline {
            usleep(25_000)
        }
        #expect(!AgentSocketProbe.isListening(at: socket))
    }

    /// A session that only writes down what it's asked.
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [AgentRequest] = []
        func add(_ request: AgentRequest) { lock.withLock { requests.append(request) } }
        var all: [AgentRequest] { lock.withLock { requests } }
    }

    @Test func leftoverArgumentsAreRefusedAndTimeoutsPassedOn() throws {
        let (dir, socket) = try Self.makeTempSocketDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let heard = Recorder()
        let server = AgentSocketServer(socketURL: socket) { request, _ in
            heard.add(request)
            return .success(id: request.id, result: .object([:]))
        }
        try server.start()
        defer { server.stop() }

        // Each used to run without the rest, on the default session at that.
        for args in [["reload", "--session", "work"], ["tabs", "extra"], ["close", "t1", "t2"], ["tab", "t1", "t2"],
                     ["fill", "#name", "two", "words"], ["select", "#plan", "Pro", "Plan"], ["hover", "#a", "#b"],
                     ["upload", "#file", "a.txt", "b.txt"], ["scroll", "down", "far"], ["scroll", "down", "10", "20"],
                     ["pdf", "text", "out.pdf"], ["pdf", "save", "a.pdf", "b.pdf"], ["dialog", "--clear", "now"],
                     ["tools", "all"], ["viewport", "800x600", "2"]] {
            let refused = try Self.runCLI(["--socket", socket.path] + args)
            #expect(refused.status == 1, "\(args)")
            #expect(refused.stderr.contains("Unexpected argument"), "\(args): \(refused.stderr)")
        }
        #expect(heard.all.isEmpty)

        for args in [["reload"], ["close", "t1"], ["fill", "#name", "two words"], ["scroll", "down", "10"], ["pdf", "outline"],
                     ["dialog", "accept", "two", "words"], ["--timeout", "90", "eval", "1"], ["--timeout", "90", "call", "slow", "{}"]] {
            #expect(try Self.runCLI(["--socket", socket.path] + args).status == 0, "\(args)")
        }
        #expect(heard.all.count == 8)
        #expect(heard.all.suffix(2).map { $0.params?["timeout"]?.doubleValue } == [88, 88])
    }

    @Test func cliEnforcesNoEvalAndFilePolicy() throws {
        let server = try LoopbackHTTPServer()
        defer { server.stop() }
        let (dir, socket) = try Self.makeTempSocketDir()
        defer {
            _ = try? Self.runCLI(["--socket", socket.path, "close-session"], timeoutSeconds: 8)
            try? FileManager.default.removeItem(at: dir)
        }

        let open = try Self.runCLI([
            "--socket", socket.path,
            "--no-eval",
            "--idle-timeout", "30",
            "open", "http://127.0.0.1:\(server.port)/",
        ])
        #expect(open.status == 0, "stderr: \(open.stderr)")

        let evalBlocked = try Self.runCLI(["--socket", socket.path, "--json", "eval", "1 + 1"])
        #expect(evalBlocked.status == 1)
        #expect(evalBlocked.stdout.contains("policy_blocked"))

        let fileBlocked = try Self.runCLI(["--socket", socket.path, "--json", "goto", "file:///etc/hosts"])
        #expect(fileBlocked.status == 1)
        #expect(fileBlocked.stdout.contains("policy_blocked"))
    }

    @Test func mcpStdioHandshakePingToolsListAndCleanEOFShutdown() throws {
        let (dir, socket) = try Self.makeTempSocketDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let rpcInput = """
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"cli-test","version":"1.0"}}}
        {"jsonrpc":"2.0","method":"notifications/initialized"}
        {"jsonrpc":"2.0","id":2,"method":"ping"}
        {"jsonrpc":"2.0","id":3,"method":"tools/list"}
        """ + "\n"

        let result = try Self.runCLI(
            ["--socket", socket.path, "mcp"],
            stdinData: Data(rpcInput.utf8),
            timeoutSeconds: 15
        )
        #expect(result.status == 0, "stderr: \(result.stderr)")
        let lines = result.stdout.split(separator: "\n").map(String.init)
        try #require(lines.count == 3, "stdout: \(result.stdout)")
        #expect(lines[0].contains("\"protocolVersion\""))
        #expect(lines[1].contains("\"id\":2"))
        #expect(lines[2].contains("browser_open"))
    }
}
