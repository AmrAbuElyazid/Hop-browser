import Darwin
import Foundation
import HopAgent
import PDFKit
import Testing
import WebKit
@testable import Hop

/// Minimal loopback HTTP server for testing live Hop tab navigation and DOM actions.
nonisolated final class LiveTestHTTPServer: @unchecked Sendable {
    var port: UInt16 { listener.port }
    private let listener: LoopbackListener
    private let queue = DispatchQueue(label: "sh.amr.hop.tests.live-http", attributes: .concurrent)
    private let routes: [String: (status: Int, contentType: String, body: Data, delayMs: Int)]
    private let headers: [String: [String: String]]
    private let onRequest: (@Sendable (String) -> Void)?

    init(
        routes: [String: (status: Int, contentType: String, body: Data, delayMs: Int)],
        headers: [String: [String: String]] = [:],
        onRequest: (@Sendable (String) -> Void)? = nil
    ) throws {
        self.routes = routes
        self.headers = headers
        self.onRequest = onRequest
        listener = try LoopbackListener()
        listener.start(on: queue) { [weak self] client in
            guard let self else { return _ = Darwin.close(client) }
            serve(client)
        }
    }

    var baseURL: String { "http://127.0.0.1:\(port)" }

    deinit {
        stop()
    }

    func stop() { listener.stop() }

    private func serve(_ cfd: Int32) {
        defer { Darwin.close(cfd) }
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.read(cfd, &buf, buf.count)
        guard n > 0 else { return }
        let reqText = String(decoding: buf[0..<n], as: UTF8.self)
        let firstLine = reqText.split(separator: "\r\n", maxSplits: 1).first ?? ""
        let parts = firstLine.split(separator: " ")
        let rawPath = parts.count >= 2 ? String(parts[1]) : "/"
        let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"

        onRequest?(path)
        let response = routes[path] ?? (404, "text/plain; charset=utf-8", Data("Not Found".utf8), 0)
        if response.delayMs > 0 {
            usleep(useconds_t(response.delayMs * 1000))
        }
        let extra = (headers[path] ?? [:]).map { "\($0.key): \($0.value)\r\n" }.joined()
        let header = "HTTP/1.1 \(response.status) OK\r\nContent-Type: \(response.contentType)\r\nContent-Length: \(response.body.count)\r\n\(extra)Connection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(response.body)
        payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let w = Darwin.write(cfd, base.advanced(by: sent), raw.count - sent)
                if w <= 0 { break }
                sent += w
            }
        }
    }
}

extension AllTests {
    @MainActor @Suite(.serialized) struct LiveAgentTests {
        @Test func agentSkillsRowKnowsWhetherTheSkillsAreCurrent() throws {
            let home = FileManager.default.temporaryDirectory.appendingPathComponent("hop-skills-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: home) }
            #expect(HopCLIInstaller.agentSkillsStatus(home: home) == .notInstalled)
            _ = try HopCLIInstaller.installAgentSkills(home: home).get()
            #expect(HopCLIInstaller.agentSkillsStatus(home: home) == .installed(["Claude Code", "Codex", "Antigravity"]))
            // A skill that differs asks for an update; a missing one doesn't.
            try "old".write(to: home.appendingPathComponent(".codex/skills/hop/SKILL.md"), atomically: true, encoding: .utf8)
            try FileManager.default.removeItem(at: home.appendingPathComponent(".gemini"))
            #expect(HopCLIInstaller.agentSkillsStatus(home: home) == .outdated(["Codex"]))
            // `hop skill install claude` installs for one agent only.
            try FileManager.default.removeItem(at: home.appendingPathComponent(".codex"))
            #expect(HopCLIInstaller.agentSkillsStatus(home: home) == .installed(["Claude Code"]))
        }

        private func makeTempSocket() throws -> (dir: URL, socketURL: URL) {
            let dir = URL(fileURLWithPath: "/tmp/ha-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            _ = chmod(dir.path, 0o700)
            return (dir, dir.appendingPathComponent("live.sock"))
        }

        private nonisolated func sendAsync(_ client: AgentSocketClient, _ request: AgentRequest, timeout: TimeInterval = 15) async throws -> AgentResponse {
            try await Task.detached(priority: .userInitiated) {
                try client.send(request, timeout: timeout)
            }.value
        }

        private func eventually(_ timeout: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while !condition() {
                guard ContinuousClock.now < deadline else { return false }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return true
        }

        @Test func disabledByDefaultAndToggleLifecycle() async throws {
            let browser = Scratch.browser()
            let (dir, sockURL) = try makeTempSocket()
            defer {
                browser.settings.agentEnabled = false
                try? FileManager.default.removeItem(at: dir)
            }
            browser.library.liveAgentSocketOverride = sockURL

            // Off by default: no server, no socket file.
            #expect(!browser.settings.agentEnabled)
            #expect(browser.liveAgentServer == nil)
            #expect(!FileManager.default.fileExists(atPath: sockURL.path))

            // Enable -> starts server & responds to minimal unauthenticated ping.
            browser.settings.agentEnabled = true
            #expect(browser.liveAgentServer?.isRunning == true)
            #expect(AgentSocketProbe.isListening(at: sockURL))

            let client = AgentSocketClient(socketURL: sockURL)
            let ping = try await sendAsync(client, AgentRequest(method: "ping"))
            #expect(ping.ok)
            #expect(ping.result?["mode"]?.stringValue == "live")
            #expect(ping.result?["requiresAuth"]?.boolValue == true)

            // Disable -> stops cleanly and unlinks socket immediately.
            browser.settings.agentEnabled = false
            #expect(browser.liveAgentServer == nil)
            #expect(!AgentSocketProbe.isListening(at: sockURL))
            #expect(!FileManager.default.fileExists(atPath: sockURL.path))

            // Re-enable immediately -> no stale-socket race!
            browser.settings.agentEnabled = true
            #expect(browser.liveAgentServer?.isRunning == true)
            #expect(AgentSocketProbe.isListening(at: sockURL))
        }

        @Test func authRejectionConsentTimeoutAndRevocation() async throws {
            let browser = Scratch.browser()
            let (dir, sockURL) = try makeTempSocket()
            defer {
                browser.settings.agentEnabled = false
                try? FileManager.default.removeItem(at: dir)
            }
            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            let client = AgentSocketClient(socketURL: sockURL)

            // Unauthenticated or wrong-token requests must be rejected.
            let unauth = try await sendAsync(client, AgentRequest(method: "tabs"))
            #expect(!unauth.ok)
            #expect(unauth.error?.code == "unauthorized")

            let badTok = try await sendAsync(client, AgentRequest(method: "tabs", token: "deadbeef"))
            #expect(!badTok.ok)
            #expect(badTok.error?.code == "unauthorized")

            // User clicks Deny -> rejected, and cooldown blocks immediate retry spam.
            server.approvalRejectCooldownSeconds = 1.0
            server.approvalHandler = { _ in .denied }
            let denied = try await sendAsync(client, AgentRequest(method: "request_session"))
            #expect(!denied.ok)
            #expect(denied.error?.code == "denied")

            let spammed = try await sendAsync(client, AgentRequest(method: "request_session"))
            #expect(!spammed.ok)
            #expect(spammed.error?.code == "policy_blocked")

            // Consent sheet times out when ignored (disable cooldown for deterministic test).
            server.approvalRejectCooldownSeconds = 0
            server.approvalHandler = nil
            server.approvalTimeoutSeconds = 0.25
            let timedOut = try await sendAsync(client, AgentRequest(method: "request_session"))
            #expect(!timedOut.ok)
            #expect(timedOut.error?.code == "timeout")
            #expect(server.pendingApproval == nil)

            // Relative --allow-file path must be rejected server-side.
            let relFile = try await sendAsync(client, AgentRequest(method: "request_session", params: ["allowFiles": .array([.string(".")])]))
            #expect(!relFile.ok)
            #expect(relFile.error?.code == "invalid_params")

            // Requester requesting escalated scope + eval must NOT pre-escalate consent sheet defaults.
            var capturedApproval: PendingAgentApproval?
            server.approvalHandler = { approval in
                capturedApproval = approval
                return AgentApprovalDecision(approved: true, scope: approval.initialScope, readOnly: false, allowEval: approval.initialAllowEval, allowFiles: false, debug: false)
            }
            let connected = try await sendAsync(client, AgentRequest(
                method: "request_session",
                params: ["scope": .string("all_spaces"), "allowEval": .bool(true), "debug": .bool(true), "timeout": .double(120)]
            ))
            #expect(connected.ok)
            #expect(capturedApproval?.initialScope == .agentSpace)
            #expect(capturedApproval?.requestedScope == .allSpaces)
            #expect(capturedApproval?.initialAllowEval == false)
            #expect(capturedApproval?.requestedAllowEval == true)
            let remainingSecs = capturedApproval?.expiresAt.timeIntervalSinceNow ?? 0
            #expect(remainingSecs > 90 && remainingSecs <= 125)
            let token = try #require(connected.result?["token"]?.stringValue)
            #expect(token.count == 64)
            #expect(server.sessions.count == 1)

            let status = try await sendAsync(client, AgentRequest(method: "status", token: token))
            #expect(status.ok)
            #expect(status.result?["scope"]?.stringValue == "agent_space")

            let disc = try await sendAsync(client, AgentRequest(method: "disconnect", token: token))
            #expect(disc.ok)
            #expect(server.sessions.isEmpty)

            let afterDisc = try await sendAsync(client, AgentRequest(method: "status", token: token))
            #expect(!afterDisc.ok)
            #expect(afterDisc.error?.code == "unauthorized")
        }

        @Test func privateWindowsAreInvisibleAndAgentSpaceIsIsolated() async throws {
            let browser = Scratch.browser()
            let (dir, sockURL) = try makeTempSocket()
            defer {
                browser.settings.agentEnabled = false
                try? FileManager.default.removeItem(at: dir)
            }
            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            let client = AgentSocketClient(socketURL: sockURL)

            // Open a personal tab and a separate Private window tab.
            let personalSpaceID = browser.currentSpaceID
            let personalTab = browser.newTab(URL(string: "https://personal.example/")!)

            let privateBrowser = Browser.makePrivate(settings: browser.settings)
            defer { privateBrowser.closeEverything() }
            let privateTab = privateBrowser.newTab(URL(string: "https://secret-private.example/")!)
            #expect(privateBrowser.liveAgentServer == nil)

            // 1. Agent Space scope: isolated profile & space; cannot see Personal or Private tabs.
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .agentSpace, readOnly: false, allowEval: false, allowFiles: false, debug: false)
            }
            let agentConnect = try await sendAsync(client, AgentRequest(method: "request_session"))
            let agentToken = try #require(agentConnect.result?["token"]?.stringValue)

            // User's active space must NOT have been yanked away from Personal.
            #expect(browser.currentSpaceID == personalSpaceID)
            let agentSpace = try #require(browser.spaces.first { $0.source == LiveAgentServer.agentSpaceSource })
            #expect(agentSpace.profileID != browser.space(personalSpaceID)?.profileID)

            let agentTabs = try await sendAsync(client, AgentRequest(method: "tabs", token: agentToken))
            #expect(agentTabs.ok)
            let listedAgentTabs = agentTabs.result?["tabs"]?.arrayValue ?? []
            #expect(listedAgentTabs.isEmpty)

            // Cross-space tab access returns not_found (never leaks tab existence).
            let crossSpace = try await sendAsync(client, AgentRequest(method: "tab", params: ["id": .string(personalTab.id.uuidString)], token: agentToken))
            #expect(!crossSpace.ok)
            #expect(crossSpace.error?.code == "not_found")

            // Out-of-scope Space switch must return uniform not_found (never leak other Space names).
            let switchDenied = try await sendAsync(client, AgentRequest(method: "space", params: ["space": .string("Personal")], token: agentToken))
            #expect(!switchDenied.ok)
            #expect(switchDenied.error?.code == "not_found")
            let switchUUIDPrefix = try await sendAsync(client, AgentRequest(method: "space", params: ["space": .string(String(personalSpaceID.uuidString.prefix(8)))], token: agentToken))
            #expect(!switchUUIDPrefix.ok)
            #expect(switchUUIDPrefix.error?.code == "not_found")
            #expect(!(switchUUIDPrefix.error?.message.contains("Personal") ?? false))

            // 2. All non-Private Spaces scope: sees Personal + Agent, STILL never sees Private!
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .allSpaces, readOnly: true, allowEval: false, allowFiles: false, debug: false)
            }
            let allConnect = try await sendAsync(client, AgentRequest(method: "request_session"))
            let allToken = try #require(allConnect.result?["token"]?.stringValue)

            let allTabs = try await sendAsync(client, AgentRequest(method: "tabs", token: allToken))
            #expect(allTabs.ok)
            let tabIDs = Set((allTabs.result?["tabs"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue })
            #expect(tabIDs.contains(personalTab.id.uuidString))
            #expect(!tabIDs.contains(privateTab.id.uuidString))

            let privateProbe = try await sendAsync(client, AgentRequest(method: "snapshot", params: ["tab": .string(privateTab.id.uuidString)], token: allToken))
            #expect(!privateProbe.ok)
            #expect(privateProbe.error?.code == "not_found")
        }

        @Test func pauseResumeStopAndReadOnlyAndPolicyGuards() async throws {
            let browser = Scratch.browser()
            let (dir, sockURL) = try makeTempSocket()
            defer {
                browser.settings.agentEnabled = false
                try? FileManager.default.removeItem(at: dir)
            }
            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            let client = AgentSocketClient(socketURL: sockURL)

            // Read-only session blocks mutations.
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .agentSpace, readOnly: true, allowEval: false, allowFiles: false, debug: false)
            }
            let roConnect = try await sendAsync(client, AgentRequest(method: "request_session"))
            let roToken = try #require(roConnect.result?["token"]?.stringValue)

            let roOpen = try await sendAsync(client, AgentRequest(method: "open", params: ["url": .string("https://example.com")], token: roToken))
            #expect(!roOpen.ok)
            #expect(roOpen.error?.code == "read_only")

            // Interactive session without eval + with denied domain.
            browser.settings.agentDeniedDomains = ["bank.example"]
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .agentSpace, readOnly: false, allowEval: false, allowFiles: false, debug: false)
            }
            let rwConnect = try await sendAsync(client, AgentRequest(method: "request_session"))
            let rwToken = try #require(rwConnect.result?["token"]?.stringValue)
            let sessionID = try #require(UUID(uuidString: rwConnect.result?["sessionId"]?.stringValue ?? ""))

            let evalBlocked = try await sendAsync(client, AgentRequest(method: "eval", params: ["expression": .string("1+1")], token: rwToken))
            #expect(!evalBlocked.ok)
            #expect(evalBlocked.error?.code == "policy_blocked")

            let domainBlocked = try await sendAsync(client, AgentRequest(method: "open", params: ["url": .string("https://login.bank.example/")], token: rwToken))
            #expect(!domainBlocked.ok)
            #expect(domainBlocked.error?.code == "policy_blocked")

            let fileBlocked = try await sendAsync(client, AgentRequest(method: "open", params: ["url": .string("file:///etc/hosts")], token: rwToken))
            #expect(!fileBlocked.ok)
            #expect(fileBlocked.error?.code == "policy_blocked")

            // Pause -> status still works and reports paused: true; waiting RPC resumes on resume().
            server.pause(sessionID: sessionID)
            let pausedStatus = try await sendAsync(client, AgentRequest(method: "status", token: rwToken))
            #expect(pausedStatus.ok)
            #expect(pausedStatus.result?["paused"]?.boolValue == true)

            let waitingTask = Task.detached {
                try client.send(AgentRequest(method: "tabs", token: rwToken), timeout: 10)
            }
            for _ in 0..<120 where server.pauseWaiterCount(for: sessionID) == 0 {
                try await Task.sleep(for: .milliseconds(25))
            }
            try #require(server.pauseWaiterCount(for: sessionID) == 1)
            server.resume(sessionID: sessionID)
            let resumedTabs = try await waitingTask.value
            #expect(resumedTabs.ok)

            // Pause timeout returns clean `paused` error.
            server.pauseWaitTimeoutSeconds = 0.2
            server.pause(sessionID: sessionID)
            let pausedErr = try await sendAsync(client, AgentRequest(method: "tabs", token: rwToken))
            #expect(!pausedErr.ok)
            #expect(pausedErr.error?.code == "paused")

            // Pause + Stop wakes waiting RPC immediately with `unauthorized`.
            server.pauseWaitTimeoutSeconds = 10
            let stopWaitTask = Task.detached {
                try client.send(AgentRequest(method: "tabs", token: rwToken), timeout: 10)
            }
            for _ in 0..<120 where server.pauseWaiterCount(for: sessionID) == 0 {
                try await Task.sleep(for: .milliseconds(25))
            }
            try #require(server.pauseWaiterCount(for: sessionID) == 1)
            server.stop(sessionID: sessionID)
            let stoppedResp = try await stopWaitTask.value
            #expect(!stoppedResp.ok)
            #expect(stoppedResp.error?.code == "unauthorized")
        }

        @Test func aPDFInWebKitsViewerIsReadWhole() async throws {
            let file = try Data(contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/document.pdf"))
            let http = try LiveTestHTTPServer(routes: ["/file.pdf": (200, "application/pdf", file, 0)])
            defer { http.stop() }
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            browser.settings.pdfViewer = false
            let (dir, sockURL) = try makeTempSocket()
            defer {
                browser.settings.agentEnabled = false
                try? FileManager.default.removeItem(at: dir)
            }
            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .agentSpace, readOnly: false, allowEval: false, allowFiles: false, debug: false)
            }
            let client = AgentSocketClient(socketURL: sockURL)
            let token = try #require(try await sendAsync(client, AgentRequest(method: "request_session")).result?["token"]?.stringValue)
            #expect(try await sendAsync(client, AgentRequest(method: "open", params: ["url": .string(http.baseURL + "/file.pdf")], token: token)).ok)
            let read = try await sendAsync(client, AgentRequest(method: "pdf", token: token))
            #expect(read.result?["pageCount"]?.intValue == PDFDocument(data: file)?.pageCount)
        }

        /// Each command that needs only a page answers the same in Hop's windows
        /// as in a headless session.
        @Test func pageCommandsAnswerAlikeLiveAndHeadless() async throws {
            let html = """
            <!doctype html>
            <title>Both</title>
            <style>body { margin: 0; height: 5000px } #b { position: fixed; left: 10px; top: 10px; width: 80px; height: 20px }</style>
            <button id="b" onmouseover="this.dataset.seen = 1">Press</button>
            <main style="padding-top: 60px">
              <p id="p">Some words</p>
              <input id="name" aria-label="Name">
              <input id="tick" type="checkbox" aria-label="Tick">
              <select id="pick" aria-label="Pick"><option value="a">First</option><option value="b">Second</option></select>
              <form toolname="search" tooldescription="Searches" onsubmit="event.preventDefault()"><input name="q"></form>
            </main>
            <script>console.log('ready'); console.error('broken'); fetch('/missing').then(() => { document.querySelector('main').id = 'fetched' })</script>
            """
            let http = try LiveTestHTTPServer(routes: ["/both": (200, "text/html; charset=utf-8", Data(html.utf8), 0)])
            defer { http.stop() }
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            let (dir, sockURL) = try makeTempSocket()
            defer {
                browser.settings.agentEnabled = false
                try? FileManager.default.removeItem(at: dir)
            }
            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .agentSpace, readOnly: false, allowEval: true, allowFiles: false, debug: true)
            }
            let client = AgentSocketClient(socketURL: sockURL)
            let token = try #require(try await sendAsync(client, AgentRequest(method: "request_session", params: ["allowEval": .bool(true), "debug": .bool(true)])).result?["token"]?.stringValue)
            let headless = HeadlessSession(sessionName: "both", policy: AgentPolicy(allowEval: true))
            defer { headless.stop() }

            func live(_ method: String, _ params: [String: JSONValue]) async throws -> AgentResponse {
                try await sendAsync(client, AgentRequest(method: method, params: params, token: token))
            }
            for (method, params) in [
                ("open", ["url": .string(http.baseURL + "/both")]),
                ("wait", ["kind": .string("selector"), "value": .string("#fetched")]),
            ] as [(String, [String: JSONValue])] {
                #expect(try await live(method, params).ok, "\(method)")
                #expect(await headless.handle(AgentRequest(method: method, params: params)).ok, "\(method)")
            }

            let answered: [(String, [String: JSONValue])] = [
                ("snapshot", [:]),
                ("snapshot", ["interactiveOnly": .bool(true), "compact": .bool(true), "maxDepth": .int(6)]),
                ("snapshot", ["selector": .string("#name")]),
                ("text", [:]),
                ("text", ["selector": .string("#p")]),
                ("hover", ["target": .string("#b")]),
                ("eval", ["expression": .string("document.getElementById('b').dataset.seen")]),
                ("fill", ["target": .string("#name"), "value": .string("Ada")]),
                ("fill", ["target": .string("#name"), "value": .string("")]),
                ("type", ["text": .string("Grace")]),
                ("eval", ["expression": .string("document.getElementById('name').value")]),
                ("select", ["target": .string("#pick"), "value": .string("b")]),
                ("check", ["target": .string("#tick")]),
                ("check", ["target": .string("#tick"), "checked": .bool(false)]),
                ("scroll", ["direction": .string("down"), "amount": .int(300)]),
                ("console", [:]),
                ("console", ["level": .string("error"), "clear": .bool(true)]),
                ("console", [:]),
                ("network", ["failedOnly": .bool(true), "clear": .bool(true)]),
                ("network", [:]),
                ("list_tools", [:]),
                ("call_tool", ["name": .string("search"), "arguments": .object(["q": .string("hop")])]),
            ]
            let refused: [(String, [String: JSONValue])] = [
                ("call_tool", ["name": .string("none")]),
                ("hover", ["target": .string("#nowhere")]),
                ("hover", [:]), ("hover", ["target": .string("")]),
                ("fill", ["target": .string("#name")]), ("fill", ["target": .string(""), "value": .string("x")]),
                ("type", [:]),
                ("select", ["value": .string("b")]), ("select", ["target": .string(""), "value": .string("b")]),
                ("check", [:]), ("check", ["target": .string("")]),
                ("call_tool", [:]), ("call_tool", ["name": .string("")]),
            ]
            for (method, params, isAnswered) in answered.map({ ($0.0, $0.1, true) }) + refused.map({ ($0.0, $0.1, false) }) {
                let one = try await live(method, params)
                let other = await headless.handle(AgentRequest(method: method, params: params))
                #expect(one.ok == isAnswered, "\(method) \(params)")
                #expect(other.ok == isAnswered, "\(method) \(params)")
                #expect(one.error == other.error, "\(method) \(params)")
                #expect(Self.withoutTimes(one.result) == Self.withoutTimes(other.result), "\(method) \(params)")
            }
        }

        private static func withoutTimes(_ value: JSONValue?) -> JSONValue? {
            switch value {
            case .object(let fields):
                .object(fields.filter { !["ts", "durationMs"].contains($0.key) }.compactMapValues { withoutTimes($0) })
            case .array(let items): .array(items.compactMap { withoutTimes($0) })
            default: value
            }
        }

        /// A command missing what it needs leaves the tabs alone: none is woken,
        /// and none is marked as the agent's.
        @Test func aCommandMissingItsTargetTakesNoTab() async throws {
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            let (dir, sockURL) = try makeTempSocket()
            defer {
                browser.settings.agentEnabled = false
                try? FileManager.default.removeItem(at: dir)
            }
            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .currentSpace, readOnly: false, allowEval: true, allowFiles: false, debug: false)
            }
            // A tab that's asleep.
            let tab = BrowserTab(spaceID: browser.currentSpace.id, url: URL(string: "about:blank"))
            browser.tabs[tab.id] = tab
            browser.currentSpace.today.append(tab.id)
            let client = AgentSocketClient(socketURL: sockURL)
            let token = try #require(try await sendAsync(client, AgentRequest(method: "request_session", params: ["allowEval": .bool(true)])).result?["token"]?.stringValue)
            for method in ["hover", "fill", "type", "select", "check", "eval", "call_tool"] {
                let reply = try await sendAsync(client, AgentRequest(method: method, params: ["tab": .string(tab.id.uuidString)], token: token))
                #expect(reply.error?.code == "invalid_params", "\(method)")
                #expect(!server.isTabControlled(tab, in: browser), "\(method)")
                #expect(tab.webView == nil, "\(method)")
            }
            // Console capture that wasn't approved is refused before the page is asked.
            for method in ["console", "network"] {
                let reply = try await sendAsync(client, AgentRequest(method: method, params: ["tab": .string(tab.id.uuidString)], token: token))
                #expect(reply.error?.code == "policy_blocked", "\(method)")
                #expect(tab.webView == nil, "\(method)")
            }
        }

        @Test func liveTabOpenSnapshotInteractSplitDebugAndPasswordSuppression() async throws {
            let html = """
            <!doctype html>
            <html><head><title>Live Agent Fixture</title></head>
            <body>
              <main>
                <h1>Live Demo</h1>
                <label for="name">Name</label>
                <input id="name" type="text" placeholder="Your name">
                <input id="secret" type="password" value="hunter2">
                <button id="go" onclick="document.getElementById('out').textContent = 'Hello ' + document.getElementById('name').value">Greet</button>
                <button id="ask" onclick="document.getElementById('dlg').textContent = confirm('Proceed?') ? 'yes' : 'no'">Ask</button>
                <input id="file" type="file">
                <div id="out"></div>
                <div id="dlg"></div>
              </main>
            </body></html>
            """
            let secondHTML = "<!doctype html><html><head><title>Second Pane</title></head><body><p>Split pane content</p></body></html>"
            let http = try LiveTestHTTPServer(routes: [
                "/": (200, "text/html; charset=utf-8", Data(html.utf8), 0),
                "/second": (200, "text/html; charset=utf-8", Data(secondHTML.utf8), 0),
                "/api": (200, "application/json", Data(#"{"ok":true}"#.utf8), 0),
            ])
            defer { http.stop() }

            let browser = Scratch.browser()
            let (dir, sockURL) = try makeTempSocket()
            defer {
                browser.settings.agentEnabled = false
                try? FileManager.default.removeItem(at: dir)
            }
            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .agentSpace, readOnly: false, allowEval: true, allowFiles: false, debug: false)
            }

            let client = AgentSocketClient(socketURL: sockURL)
            let connect = try await sendAsync(client, AgentRequest(method: "request_session"))
            let token = try #require(connect.result?["token"]?.stringValue)

            // Open page inside live Hop's Agent Space.
            let opened = try await sendAsync(client, AgentRequest(method: "open", params: ["url": .string(http.baseURL + "/")], token: token))
            #expect(opened.ok)
            let tabIDString = try #require(opened.result?["tab"]?["id"]?.stringValue)
            let tabUUID = try #require(UUID(uuidString: tabIDString))
            let liveTab = try #require(browser.tabs[tabUUID])
            #expect(browser.isAgentControlled(liveTab))
            #expect(server.shouldSuppressPasswordUI(for: liveTab, in: browser))
            #expect(server.shouldSuppressPasskeys(for: liveTab, in: browser))
            // Its clicks don't replace what's on the clipboard.
            browser.settings.copyOnSelect = true
            let livePage = try #require(liveTab.webView)
            #expect(!CopyOnSelect.copies(from: livePage, in: browser))

            // Snapshot masks password values and exposes @e1 refs.
            let snap = try await sendAsync(client, AgentRequest(method: "snapshot", params: ["interactiveOnly": .bool(true)], token: token))
            #expect(snap.ok)
            let tree = snap.result?["tree"]?.stringValue ?? ""
            #expect(!tree.contains("hunter2"))
            #expect(tree.contains("Greet"))

            // Fill + click + eval.
            let fill = try await sendAsync(client, AgentRequest(method: "fill", params: ["target": .string("#name"), "value": .string("Amr")], token: token))
            #expect(fill.ok)
            let click = try await sendAsync(client, AgentRequest(method: "click", params: ["target": .string("#go")], token: token))
            #expect(click.ok)
            let evalOut = try await sendAsync(client, AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('out').textContent")], token: token))
            #expect(evalOut.ok)
            #expect(evalOut.result?["value"]?.stringValue == "Hello Amr")

            // Non-blocking JS confirm dialog handled via armed rule.
            let arm = try await sendAsync(client, AgentRequest(method: "dialog", params: ["action": .string("accept")], token: token))
            #expect(arm.ok)
            let askClick = try await sendAsync(client, AgentRequest(method: "click", params: ["target": .string("#ask")], token: token))
            #expect(askClick.ok)
            let dlgResult = try await sendAsync(client, AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('dlg').textContent")], token: token))
            #expect(dlgResult.result?["value"]?.stringValue == "yes")

            // An upload's reply has the shape a headless session's has.
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("hop-live-upload-\(UUID().uuidString.prefix(6)).txt")
            try Data("hello".utf8).write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            let upload = try await sendAsync(client, AgentRequest(method: "upload", params: ["target": .string("#file"), "path": .string(file.path)], token: token))
            #expect(upload.result?["uploaded"]?.stringValue == file.lastPathComponent)
            #expect(upload.result?["path"]?.stringValue == file.resolvingSymlinksInPath().path)

            // Console/debug capture is blocked when the session was NOT approved with debug consent!
            let consoleBefore = try await sendAsync(client, AgentRequest(method: "console", token: token))
            #expect(!consoleBefore.ok)
            #expect(consoleBefore.error?.code == "policy_blocked")

            let dbgStatusBlocked = try await sendAsync(client, AgentRequest(method: "debug", params: ["status": .bool(true)], token: token))
            #expect(dbgStatusBlocked.ok)
            #expect(dbgStatusBlocked.result?["debug"]?.boolValue == false)
            #expect(dbgStatusBlocked.result?["allowed"]?.boolValue == false)

            let dbgOnBlocked = try await sendAsync(client, AgentRequest(method: "debug", params: ["enabled": .bool(true)], token: token))
            #expect(!dbgOnBlocked.ok)
            #expect(dbgOnBlocked.error?.code == "policy_blocked")

            let openDebugBlocked = try await sendAsync(client, AgentRequest(method: "open", params: ["url": .string(http.baseURL + "/second"), "debug": .bool(true)], token: token))
            #expect(!openDebugBlocked.ok)
            #expect(openDebugBlocked.error?.code == "policy_blocked")

            // Dialog history clear works cleanly in live mode.
            let dlgClear = try await sendAsync(client, AgentRequest(method: "dialog", params: ["clear": .bool(true)], token: token))
            #expect(dlgClear.ok)
            #expect((dlgClear.result?["cleared"]?.intValue ?? 0) >= 1)
            let dlgAfterClear = try await sendAsync(client, AgentRequest(method: "dialog", token: token))
            let remainingLiveDialogs = dlgAfterClear.result?["dialogs"]?.arrayValue ?? []
            #expect(remainingLiveDialogs.isEmpty)

            // Separate concurrent session approved WITH debug consent can capture console/network and toggle debug off/on!
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .agentSpace, readOnly: false, allowEval: true, allowFiles: false, debug: true)
            }
            let dbgConn = try await sendAsync(client, AgentRequest(method: "request_session", params: ["debug": .bool(true)]))
            #expect(dbgConn.ok)
            let dbgToken = try #require(dbgConn.result?["token"]?.stringValue)
            #expect(server.sessions.count == 2)

            let dbgOn = try await sendAsync(client, AgentRequest(method: "debug", params: ["enabled": .bool(true)], token: dbgToken))
            #expect(dbgOn.ok)
            _ = try await sendAsync(client, AgentRequest(
                method: "eval",
                params: ["expression": .string("console.warn('live-warn'); await fetch('/api'); true")],
                token: dbgToken
            ))
            let consoleAfter = try await sendAsync(client, AgentRequest(method: "console", params: ["level": .string("warn")], token: dbgToken))
            #expect(consoleAfter.ok)
            let warnTexts = (consoleAfter.result?["entries"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }
            #expect(warnTexts.contains { $0.contains("live-warn") })

            let netAfter = try await sendAsync(client, AgentRequest(method: "network", token: dbgToken))
            #expect(netAfter.ok)
            let netURLs = (netAfter.result?["entries"]?.arrayValue ?? []).compactMap { $0["url"]?.stringValue }
            #expect(netURLs.contains { $0.contains("/api") })

            // Turning debug off immediately unhooks the live page observer and removes the symbol.
            let dbgOff = try await sendAsync(client, AgentRequest(method: "debug", params: ["enabled": .bool(false)], token: dbgToken))
            #expect(dbgOff.ok)
            let diagAfterOff = try await sendAsync(client, AgentRequest(
                method: "eval",
                params: ["expression": .string("typeof window[Symbol.for('sh.amr.hop.agentDiag')]")],
                token: dbgToken
            ))
            #expect(diagAfterOff.result?["value"]?.stringValue == "undefined")
            _ = try await sendAsync(client, AgentRequest(method: "disconnect", token: dbgToken))

            // Screenshot refuses non-.png output path, accepts .png output path.
            let badShot = try await sendAsync(client, AgentRequest(method: "screenshot", params: ["path": .string("/tmp/nope.zshrc")], token: token))
            #expect(!badShot.ok)
            #expect(badShot.error?.code == "policy_blocked")

            // Split with unknown UUID returns not_found (never parsed as URL and leaves zero stray tabs).
            let tabCountBeforeBadSplit = browser.spaces.flatMap(\.allTabIDs).count
            let badSplit = try await sendAsync(client, AgentRequest(method: "split", params: ["target": .string("00000000-0000-0000-0000-000000000000")], token: token))
            #expect(!badSplit.ok)
            #expect(badSplit.error?.code == "not_found")
            #expect(browser.spaces.flatMap(\.allTabIDs).count == tabCountBeforeBadSplit)

            // Split View creates a real 2-pane split in Agent Space.
            let splitResp = try await sendAsync(client, AgentRequest(method: "split", params: ["target": .string(http.baseURL + "/second")], token: token))
            #expect(splitResp.ok)
            let splitRecord = browser.split(of: liveTab)
            #expect(splitRecord?.tabIDs.count == 2)

            // Disconnect cleans up agent control badge.
            let disc = try await sendAsync(client, AgentRequest(method: "disconnect", token: token))
            #expect(disc.ok)
            #expect(!browser.isAgentControlled(liveTab))
            #expect(CopyOnSelect.copies(from: livePage, in: browser))
        }

        /// "Wait until idle" on a page that puts its own object where Hop's
        /// debug observer would be, with a number no Int can hold.
        @Test func aPageCantAnswerAnIdleWaitForHop() async throws {
            let page = """
            <!doctype html><title>Trap</title><script>
            window.asked = 0
            Object.defineProperty(window, Symbol.for('sh.amr.hop.agentDiag'), { get() { asked++; return { inflightCount: () => 1e300 } } })
            </script>
            """
            let http = try LiveTestHTTPServer(routes: ["/": (200, "text/html", Data(page.utf8), 0)])
            let browser = Scratch.browser()
            let (dir, sockURL) = try makeTempSocket()
            defer {
                http.stop()
                browser.settings.agentEnabled = false
                for tab in Array(browser.tabs.values) { browser.close(tab) }
                try? FileManager.default.removeItem(at: dir)
            }
            let tab = browser.newTab(try #require(URL(string: http.baseURL + "/")))
            try #require(await eventually { tab.webView?.title == "Trap" })
            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .currentSpace, readOnly: true, allowEval: false, allowFiles: false, debug: false)
            }
            let client = AgentSocketClient(socketURL: sockURL)
            let connect = try await sendAsync(client, AgentRequest(method: "request_session"))
            let token = try #require(connect.result?["token"]?.stringValue)

            let wait = try await sendAsync(client, AgentRequest(method: "wait", params: [
                "tab": .string(tab.id.uuidString), "kind": .string("idle"), "timeout": .double(5),
            ], token: token))
            #expect(wait.ok)
            // Nor does it hear that an agent waits.
            #expect(try await tab.webView?.evaluateJavaScript("asked", in: nil, contentWorld: .page) as? Int == 0)

            // Too large a number in a request is none.
            let text = try await sendAsync(client, AgentRequest(method: "text", params: [
                "tab": .string(tab.id.uuidString), "maxChars": .double(1e300),
            ], token: token))
            #expect(text.ok)
        }

        @Test func agentSpaceNeverHijacksUserNamedAgentSpaceOrProfile() async throws {
            let browser = Scratch.browser()
            let (dir, sockURL) = try makeTempSocket()
            defer {
                browser.settings.agentEnabled = false
                try? FileManager.default.removeItem(at: dir)
            }
            // User pre-creates their own Profile and Space both named "Agent" with sensitive tabs.
            let userAgentProfile = browser.createProfile(named: "Agent")
            let userAgentSpace = browser.createSpace(name: "Agent", tint: .blue, profileID: userAgentProfile.id)
            let userSecretTab = browser.newTab(URL(string: "https://user-agent-space.example/")!, in: userAgentSpace)

            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .agentSpace, readOnly: false, allowEval: false, allowFiles: false, debug: false)
            }

            let client = AgentSocketClient(socketURL: sockURL)
            let conn = try await sendAsync(client, AgentRequest(method: "request_session"))
            #expect(conn.ok)
            let token = try #require(conn.result?["token"]?.stringValue)

            // Hop must create a distinct Space (`source == "hop:agent"`) AND distinct Profile UUID.
            let hopAgentSpace = try #require(browser.spaces.first { $0.source == LiveAgentServer.agentSpaceSource })
            #expect(hopAgentSpace.id != userAgentSpace.id)
            #expect(hopAgentSpace.profileID != userAgentProfile.id)
            #expect(browser.settings.agentProfileID == hopAgentSpace.profileID)

            // Agent must NOT see the user's "Agent" Space tab.
            let tabs = try await sendAsync(client, AgentRequest(method: "tabs", token: token))
            let listedIDs = Set((tabs.result?["tabs"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue })
            #expect(!listedIDs.contains(userSecretTab.id.uuidString))
        }

        private nonisolated final class AtomicCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            var count: Int { lock.withLock { value } }
        }

        /// Stop and Pause end a trusted click between its presses.
        @Test func stopAndPauseEndATrustedClick() async throws {
            func html(_ title: String) -> Data {
                Data("""
                <!doctype html><title>\(title)</title><style>body { margin: 0 } a { display: block; height: 36px }</style>
                <a id="row">row</a><script>window.presses = 0; addEventListener('mousedown', () => presses++)</script>
                """.utf8)
            }
            let http = try LiveTestHTTPServer(routes: ["/": (200, "text/html", html("Row"), 0)])
            defer { http.stop() }
            let page = try await LinkPage(try #require(URL(string: http.baseURL + "/")), rows: ["row"], visible: true)
            let browser = page.browser
            let (dir, sockURL) = try makeTempSocket()
            defer {
                browser.settings.agentEnabled = false
                page.close()
                try? FileManager.default.removeItem(at: dir)
            }
            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .currentSpace, readOnly: false, allowEval: false, allowFiles: false, debug: false)
            }
            let client = AgentSocketClient(socketURL: sockURL)
            func presses() async throws -> Int? {
                try await page.webView.evaluateJavaScript("presses", in: nil, contentWorld: .page) as? Int
            }
            func click(_ count: Int, token: String) async throws -> AgentResponse {
                try await sendAsync(client, AgentRequest(method: "click", params: [
                    "tab": .string(page.tab.id.uuidString), "target": .string("#row"),
                    "trusted": .bool(true), "clickCount": .int(count),
                ], token: token))
            }

            var before = 0
            for ending in ["unauthorized", "paused"] {
                let connect = try await sendAsync(client, AgentRequest(method: "request_session"))
                let token = try #require(connect.result?["token"]?.stringValue)
                let sessionID = try #require(UUID(uuidString: connect.result?["sessionId"]?.stringValue ?? ""))
                // As many as a page has a use for, and no more.
                #expect(try await click(3, token: token).ok)
                before += 3
                #expect(await eventually { page.webView.title == "Row" })
                #expect(try await presses() == before)
                for count in [0, 4, 200] {
                    #expect(try await click(count, token: token).error?.code == "invalid_params")
                }

                // Stopped or paused as the first press lands.
                server.onTrustedPressForTesting = {
                    server.onTrustedPressForTesting = nil
                    Task { @MainActor in
                        if ending == "paused" { server.pause(sessionID: sessionID) } else { server.stop(sessionID: sessionID) }
                    }
                }
                let ended = try await click(3, token: token)
                #expect(ended.error?.code == ending)
                before += 1
                try await Task.sleep(for: .milliseconds(200))
                #expect(try await presses() == before)
                server.stop(sessionID: sessionID)
            }
        }

        @Test func supersededNavigationAndStopCancellationAndAbandonedConnect() async throws {
            let slowHits = AtomicCounter()
            let http = try LiveTestHTTPServer(routes: [
                "/slow": (200, "text/html; charset=utf-8", Data("<html><title>Slow</title><body>slow</body></html>".utf8), 900),
                "/fast": (200, "text/html; charset=utf-8", Data("<html><title>Fast</title><body>fast</body></html>".utf8), 0),
            ], onRequest: { path in
                if path == "/slow" { slowHits.increment() }
            })
            defer { http.stop() }

            let browser = Scratch.browser()
            let (dir, sockURL) = try makeTempSocket()
            defer {
                browser.settings.agentEnabled = false
                try? FileManager.default.removeItem(at: dir)
            }
            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)

            // 1. Abandoned `request_session` (client closes socket early) cancels pending approval cleanly.
            server.approvalHandler = nil
            server.approvalTimeoutSeconds = 30
            let rawFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            try #require(rawFD >= 0)
            var rawClosed = false
            defer { if !rawClosed { Darwin.close(rawFD) } }
            var one: Int32 = 1
            _ = setsockopt(rawFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = Array(sockURL.path.utf8)
            withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                raw.copyBytes(from: pathBytes)
                raw[pathBytes.count] = 0
            }
            let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \sockaddr_un.sun_path) ?? 2
            let addrLen = socklen_t(pathOffset + pathBytes.count + 1)
            addr.sun_len = UInt8(addrLen)
            let connectedRC = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.connect(rawFD, sa, addrLen)
                }
            }
            #expect(connectedRC == 0)
            let reqBytes = Data("{\"id\":\"abandoned\",\"method\":\"request_session\"}\n".utf8)
            _ = reqBytes.withUnsafeBytes { Darwin.write(rawFD, $0.baseAddress, $0.count) }
            // Wait until Hop shows the pending approval, then close socket abruptly (simulating Ctrl-C).
            for _ in 0..<120 where server.pendingApproval == nil {
                try await Task.sleep(for: .milliseconds(25))
            }
            try #require(server.pendingApproval != nil)
            Darwin.close(rawFD)
            rawClosed = true
            for _ in 0..<120 where server.pendingApproval != nil {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(server.pendingApproval == nil)
            #expect(server.sessions.isEmpty)

            // 2. Superseded navigation must NOT get a fake timeout from the superseded waiter's cancelled sleep.
            server.approvalRejectCooldownSeconds = 0
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .agentSpace, readOnly: false, allowEval: false, allowFiles: false, debug: false)
            }
            let client = AgentSocketClient(socketURL: sockURL)
            let conn = try await sendAsync(client, AgentRequest(method: "request_session"))
            let token = try #require(conn.result?["token"]?.stringValue)
            let sessionID = try #require(UUID(uuidString: conn.result?["sessionId"]?.stringValue ?? ""))

            let firstOpen = try await sendAsync(client, AgentRequest(method: "open", params: ["url": .string(http.baseURL + "/fast")], token: token))
            #expect(firstOpen.ok)

            // Start a slow navigation, wait until /slow actually hits the server, then supersede with /fast.
            let slowTask = Task.detached {
                try client.send(AgentRequest(method: "goto", params: ["url": .string(http.baseURL + "/slow"), "timeout": .double(5.0)], token: token), timeout: 10)
            }
            for _ in 0..<200 where slowHits.count < 1 {
                try await Task.sleep(for: .milliseconds(15))
            }
            try #require(slowHits.count >= 1)
            let fastSupersede = try await sendAsync(client, AgentRequest(method: "goto", params: ["url": .string(http.baseURL + "/fast"), "timeout": .double(5.0)], token: token))
            #expect(fastSupersede.ok)
            #expect(fastSupersede.result?["tab"]?["title"]?.stringValue == "Fast")
            let slowResp = try await slowTask.value
            #expect(!slowResp.ok)

            // 3. Stopping a session while a slow navigation is in flight cancels it immediately with `unauthorized`.
            let slowBeforeStop = Task.detached {
                try client.send(AgentRequest(method: "goto", params: ["url": .string(http.baseURL + "/slow"), "timeout": .double(5.0)], token: token), timeout: 10)
            }
            for _ in 0..<200 where slowHits.count < 2 {
                try await Task.sleep(for: .milliseconds(15))
            }
            try #require(slowHits.count >= 2)
            server.stop(sessionID: sessionID)
            let stoppedNavResp = try await slowBeforeStop.value
            #expect(!stoppedNavResp.ok)
            #expect(stoppedNavResp.error?.code == "unauthorized")
        }

        /// An offer to fill a password that's up when an agent takes the tab
        /// goes, and picking it at that moment fills nothing.
        @Test func anAgentTakingATabEndsItsFillOffer() async throws {
            Passwords.forTests = true
            Passwords.all().forEach(Passwords.delete)
            defer { Passwords.all().forEach(Passwords.delete) }
            let form = "<!doctype html><title>Sign in</title><form><input id=u autocomplete=username><input id=p type=password></form>"
            let http = try LiveTestHTTPServer(routes: ["/": (200, "text/html", Data(form.utf8), 0)])
            let browser = Scratch.browser()
            let (dir, sockURL) = try makeTempSocket()
            defer {
                http.stop()
                browser.settings.agentEnabled = false
                for tab in Array(browser.tabs.values) { browser.close(tab) }
                try? FileManager.default.removeItem(at: dir)
            }
            let tab = browser.newTab(try #require(URL(string: http.baseURL + "/")))
            let webView = try #require(tab.webView)
            try #require(await eventually { webView.title == "Sign in" && !webView.isLoading })
            let cred = Credential(host: "127.0.0.1", username: "ada")
            #expect(Passwords.save("pw", for: cred))
            func password() async throws -> String? {
                try await webView.evaluateJavaScript("p.value", in: nil, contentWorld: .page) as? String
            }
            // Hop's own script says so as the field gets the focus.
            func offer() async throws -> PasswordOffer {
                _ = try await webView.evaluateJavaScript("u.blur(); u.focus(); 1", in: nil, contentWorld: .page)
                try #require(await eventually { browser.passwordOffer != nil })
                return try #require(browser.passwordOffer)
            }

            #expect(try await offer() == .fill(host: cred.host, accounts: [cred]))
            browser.fill(cred)
            #expect(await eventually { browser.passwordOffer == nil })
            try await Task.sleep(for: .milliseconds(200))
            #expect(try await password() == "pw")
            _ = try await webView.evaluateJavaScript("p.value = ''; 1", in: nil, contentWorld: .page)

            _ = try await offer()
            let target = try #require(browser.fillTarget)
            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .currentSpace, readOnly: true, allowEval: false, allowFiles: false, debug: false)
            }
            let client = AgentSocketClient(socketURL: sockURL)
            let connect = try await sendAsync(client, AgentRequest(method: "request_session"))
            let token = try #require(connect.result?["token"]?.stringValue)
            #expect(browser.passwordOffer != nil)
            #expect(try await sendAsync(client, AgentRequest(method: "snapshot", params: ["tab": .string(tab.id.uuidString)], token: token)).ok)
            #expect(browser.passwordOffer == nil)

            // Picked all the same, as the bar went.
            browser.fillTarget = target
            browser.fill(cred)
            try await Task.sleep(for: .milliseconds(300))
            #expect(try await password() == "")
        }

        @Test func liveWebMCPDeclarativeDebugToggleAndTrustedKeyBlocking() async throws {
            let html = """
            <!doctype html>
            <html><head><title>Live WebMCP</title></head><body>
              <form id="f" toolname="lookup" tooldescription="Lookup item" toolautosubmit>
                <input name="id" type="text" required>
              </form>
              <div id="res">empty</div>
              <button id="tclick" type="button" style="padding:10px 20px;">Live Trusted Click</button>
              <div id="tclick-out">0</div>
              <script>
                document.getElementById('tclick').addEventListener('click', (e) => {
                  document.getElementById('tclick-out').textContent = 'trusted:' + String(e.isTrusted);
                });
                document.getElementById('f').addEventListener('submit', (e) => {
                  e.preventDefault();
                  document.getElementById('res').textContent = 'got:' + e.target.querySelector('[name="id"]').value;
                });
                if (navigator.modelContext) {
                  navigator.modelContext.registerTool({
                    name: 'live_ping',
                    description: 'Ping imperative live tool',
                    execute: () => ({ pong: true })
                  });
                }
              </script>
            </body></html>
            """
            let http = try LiveTestHTTPServer(routes: [
                "/": (200, "text/html; charset=utf-8", Data(html.utf8), 0),
            ])
            defer { http.stop() }

            let browser = Scratch.browser()
            let (dir, sockURL) = try makeTempSocket()
            defer {
                browser.settings.agentEnabled = false
                try? FileManager.default.removeItem(at: dir)
            }
            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            let client = AgentSocketClient(socketURL: sockURL)

            // Interactive session without debug: zero `.page`-world WebMCP shim, yet declarative `<form toolname>` works.
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .agentSpace, readOnly: false, allowEval: true, allowFiles: false, debug: false)
            }
            let conn = try await sendAsync(client, AgentRequest(method: "request_session"))
            let token = try #require(conn.result?["token"]?.stringValue)

            let opened = try await sendAsync(client, AgentRequest(method: "open", params: ["url": .string(http.baseURL + "/")], token: token))
            #expect(opened.ok)
            let initialTabs = browser.spaces.flatMap(\.allTabIDs).count

            // 1. Verify zero `.page`-world shim was injected on non-debug live tab.
            let shimCheck = try await sendAsync(client, AgentRequest(method: "eval", params: ["expression": .string("typeof window[Symbol.for('sh.amr.hop.webmcp')]")], token: token))
            #expect(shimCheck.result?["value"]?.stringValue == "undefined")

            let listed = try await sendAsync(client, AgentRequest(method: "list_tools", token: token))
            #expect(listed.ok)
            let names = (listed.result?["tools"]?.arrayValue ?? []).compactMap { $0["name"]?.stringValue }
            #expect(names == ["lookup"])

            let called = try await sendAsync(client, AgentRequest(method: "call_tool", params: [
                "name": .string("lookup"),
                "arguments": .object(["id": .string("42")]),
            ], token: token))
            #expect(called.ok)
            let out = try await sendAsync(client, AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('res').textContent")], token: token))
            #expect(out.result?["value"]?.stringValue == "got:42")

            // 2. Trusted event & output-path safety in live mode:
            //    - Interactive live screenshot and pdf save cannot write outside temp / approved --allow-file roots.
            let outsideShot = try await sendAsync(client, AgentRequest(method: "screenshot", params: ["path": .string("~/Desktop/hop-blocked-shot.png")], token: token))
            #expect(!outsideShot.ok)
            #expect(outsideShot.error?.code == "policy_blocked")
            let outsidePDF = try await sendAsync(client, AgentRequest(method: "pdf", params: ["mode": .string("save"), "path": .string("~/Documents/hop-blocked-doc.pdf")], token: token))
            #expect(!outsidePDF.ok)
            #expect(outsidePDF.error?.code == "policy_blocked")

            //    - Unattached or hidden background tab refuses trusted key & click events (`policy_blocked`).
            let unattachedPress = try await sendAsync(client, AgentRequest(method: "press", params: ["key": .string("Enter"), "trusted": .bool(true)], token: token))
            #expect(!unattachedPress.ok)
            #expect(unattachedPress.error?.code == "policy_blocked")

            let openedTabID = try #require(opened.result?["tab"]?["id"]?.stringValue)
            let openedUUID = try #require(UUID(uuidString: openedTabID))
            let agentTab = try #require(browser.tabs[openedUUID])
            let liveWV = try #require(agentTab.webView)
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
            liveWV.frame = container.bounds
            container.addSubview(liveWV)
            let hostWin = NSWindow(contentRect: container.bounds,
                                   styleMask: [.titled], backing: .buffered, defer: false)
            hostWin.contentView = container
            defer { hostWin.orderOut(nil); hostWin.contentView = nil }

            //    - Even mounted in an NSWindow, a hidden Agent Space tab (`!browser.isShowing`) blocks trusted click & press.
            let hiddenTrustedClick = try await sendAsync(client, AgentRequest(method: "click", params: ["target": .string("#res"), "trusted": .bool(true)], token: token))
            #expect(!hiddenTrustedClick.ok)
            #expect(hiddenTrustedClick.error?.code == "policy_blocked")

            //    - Reveal the tab so `browser.isShowing(agentTab)` is true.
            let shown = try await sendAsync(client, AgentRequest(method: "show", token: token))
            #expect(shown.ok)

            //    - Ordered-out / non-visible window still blocks trusted click & press (`policy_blocked`).
            let orderedOutClick = try await sendAsync(client, AgentRequest(method: "click", params: ["target": .string("#tclick"), "trusted": .bool(true)], token: token))
            #expect(!orderedOutClick.ok)
            #expect(orderedOutClick.error?.code == "policy_blocked")

            //    - Make the test host window visible off-screen so we can test covered vs uncovered trusted input.
            hostWin.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
            hostWin.orderBack(nil)

            //    - Trusted click covered by an overlay (like a banner/notice card) is blocked by hitTest.
            let overlay = NSView(frame: container.bounds)
            container.addSubview(overlay)
            let coveredClick = try await sendAsync(client, AgentRequest(method: "click", params: ["target": .string("#res"), "trusted": .bool(true)], token: token))
            #expect(!coveredClick.ok)
            #expect(coveredClick.error?.code == "policy_blocked")
            overlay.removeFromSuperview()

            //    - Trusted right-click is blocked so native context menus can't be triggered.
            let trustedRight = try await sendAsync(client, AgentRequest(method: "click", params: ["target": .string("#res"), "button": .string("right"), "trusted": .bool(true)], token: token))
            #expect(!trustedRight.ok)
            #expect(trustedRight.error?.code == "policy_blocked")

            //    - Cmd+W / Cmd+Q / Ctrl+Tab trusted chords are blocked and close nothing!
            for blockedChord in ["Cmd+w", "Cmd+Shift+W", "Cmd+q", "Ctrl+Tab"] {
                let resp = try await sendAsync(client, AgentRequest(method: "press", params: ["key": .string(blockedChord), "trusted": .bool(true)], token: token))
                #expect(!resp.ok, "Expected live trusted chord \(blockedChord) to be blocked")
                #expect(resp.error?.code == "policy_blocked")
            }
            #expect(browser.spaces.flatMap(\.allTabIDs).count == initialTabs)

            //    - Safe non-command trusted key (Tab) and trusted click succeed on a visible, attached window.
            let safeTrusted = try await sendAsync(client, AgentRequest(method: "press", params: ["key": .string("Tab"), "trusted": .bool(true)], token: token))
            #expect(safeTrusted.ok)

            let trustedClickResp = try await sendAsync(client, AgentRequest(method: "click", params: ["target": .string("#tclick"), "trusted": .bool(true)], token: token))
            #expect(trustedClickResp.ok)
            let trustedClickOut = try await sendAsync(client, AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('tclick-out').textContent")], token: token))
            #expect(trustedClickOut.result?["value"]?.stringValue == "trusted:true")

            // 3. Unapproved session blocks `debug on`; session approved with `debug: true` installs WebMCP shim,
            //    reload exposes imperative tool, and `debug off` immediately removes the shim.
            let unapprovedDbgOn = try await sendAsync(client, AgentRequest(method: "debug", params: ["enabled": .bool(true)], token: token))
            #expect(!unapprovedDbgOn.ok)
            #expect(unapprovedDbgOn.error?.code == "policy_blocked")

            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .agentSpace, readOnly: false, allowEval: true, allowFiles: false, debug: true)
            }
            let dbgSessionConn = try await sendAsync(client, AgentRequest(method: "request_session", params: ["debug": .bool(true)]))
            #expect(dbgSessionConn.ok)
            let dbgSessionToken = try #require(dbgSessionConn.result?["token"]?.stringValue)

            let dbgOn = try await sendAsync(client, AgentRequest(method: "debug", params: ["enabled": .bool(true)], token: dbgSessionToken))
            #expect(dbgOn.ok)
            let dbgNote = dbgOn.result?["note"]?.stringValue ?? ""
            #expect(dbgNote.contains("reload"))
            let reloaded = try await sendAsync(client, AgentRequest(method: "reload", token: dbgSessionToken))
            #expect(reloaded.ok)
            let listAfterDebug = try await sendAsync(client, AgentRequest(method: "list_tools", token: dbgSessionToken))
            #expect(listAfterDebug.ok)
            let namesAfterDebug = Set((listAfterDebug.result?["tools"]?.arrayValue ?? []).compactMap { $0["name"]?.stringValue })
            #expect(namesAfterDebug.contains("live_ping"))
            #expect(namesAfterDebug.contains("lookup"))
            let pingCall = try await sendAsync(client, AgentRequest(method: "call_tool", params: ["name": .string("live_ping")], token: dbgSessionToken))
            #expect(pingCall.ok)
            #expect(pingCall.result?["result"]?["pong"]?.boolValue == true)

            let dbgOff = try await sendAsync(client, AgentRequest(method: "debug", params: ["enabled": .bool(false)], token: dbgSessionToken))
            #expect(dbgOff.ok)
            let shimAfterOff = try await sendAsync(client, AgentRequest(method: "eval", params: ["expression": .string("typeof navigator.modelContext + ':' + typeof window[Symbol.for('sh.amr.hop.webmcp')]")], token: dbgSessionToken))
            #expect(shimAfterOff.result?["value"]?.stringValue == "undefined:undefined")
            _ = try await sendAsync(client, AgentRequest(method: "disconnect", token: dbgSessionToken))

            // 4. Read-only session can list_tools and `show`, but call_tool is blocked with `read_only`.
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .agentSpace, readOnly: true, allowEval: false, allowFiles: false, debug: false)
            }
            let roConn = try await sendAsync(client, AgentRequest(method: "request_session"))
            let roToken = try #require(roConn.result?["token"]?.stringValue)
            let roList = try await sendAsync(client, AgentRequest(method: "list_tools", token: roToken))
            #expect(roList.ok)
            let roShow = try await sendAsync(client, AgentRequest(method: "show", token: roToken))
            #expect(roShow.ok)
            let roCall = try await sendAsync(client, AgentRequest(method: "call_tool", params: ["name": .string("lookup")], token: roToken))
            #expect(!roCall.ok)
            #expect(roCall.error?.code == "read_only")

            // 5. Idle expiry cleans up abandoned sessions automatically.
            server.sessionIdleTimeoutSeconds = 10
            server.sweepIdleSessions(now: Date().addingTimeInterval(20))
            #expect(server.sessions.isEmpty)

            // 6. In shared `currentSpace` scope, dialogs on a user-owned tab are NOT silently swallowed
            //    once the agent is idle (past the 500ms command window).
            server.sessionIdleTimeoutSeconds = 30 * 60
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .currentSpace, readOnly: false, allowEval: false, allowFiles: false, debug: false)
            }
            let curConn = try await sendAsync(client, AgentRequest(method: "request_session"))
            let curToken = try #require(curConn.result?["token"]?.stringValue)
            let snapCur = try await sendAsync(client, AgentRequest(method: "snapshot", params: ["interactiveOnly": .bool(true)], token: curToken))
            #expect(snapCur.ok)
            #expect(browser.isAgentControlled(agentTab))
            try await Task.sleep(for: .milliseconds(600))
            let idleDialog = server.handleDialog(kind: "beforeunload", message: "Unsaved changes", defaultText: nil, tab: agentTab, in: browser)
            #expect(idleDialog == nil)

            let armed = try await sendAsync(client, AgentRequest(method: "dialog", params: ["action": .string("accept")], token: curToken))
            #expect(armed.ok)
            let armedDialog = server.handleDialog(kind: "confirm", message: "Proceed?", defaultText: nil, tab: agentTab, in: browser)
            #expect(armedDialog?.accepted == true)

            let dCur = try await sendAsync(client, AgentRequest(method: "disconnect", token: curToken))
            #expect(dCur.ok)
            #expect(server.sessions.isEmpty)
        }

        /// A page a blocked site made in the browser is that site's too: a
        /// statement opened as `blob:`, from a sandboxed page or not, or one
        /// written in a blank window.
        @Test(arguments: ["blob:", "sandboxed blob:", "window"])
        func aBlockedSitesOwnMadePageIsOutOfReach(kind: String) async throws {
            let made = "'<!doctype html><title>Made</title>Balance 9876'"
            let bank = "<!doctype html><title>Bank</title><script>blob = URL.createObjectURL(new Blob([\(made)], { type: 'text/html' }))</script>"
            let http = try LiveTestHTTPServer(routes: ["/": (200, "text/html", Data(bank.utf8), 0)],
                                              headers: kind.hasPrefix("sandboxed") ? ["/": ["Content-Security-Policy": "sandbox allow-scripts allow-popups"]] : [:])
            let browser = Scratch.browser()
            let (dir, sockURL) = try makeTempSocket()
            defer {
                http.stop()
                browser.settings.agentEnabled = false
                browser.settings.agentDeniedDomains = []
                for tab in Array(browser.tabs.values) { browser.close(tab) }
                try? FileManager.default.removeItem(at: dir)
            }
            let bankTab = browser.newTab(try #require(URL(string: http.baseURL + "/")))
            let webView = try #require(bankTab.webView)
            try #require(await eventually { webView.title == "Bank" })
            webView.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
            let opens = kind == "window" ? "w = window.open(''); w.document.write(\(made)); w.document.close()" : "location.href = blob"
            _ = try await webView.evaluateJavaScript(opens + "; 1", in: nil, contentWorld: .page)
            try #require(await eventually { browser.tabs.values.contains { $0.webView?.title == "Made" } }, "\(kind)")
            let tab = try #require(browser.tabs.values.first { $0.webView?.title == "Made" })

            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .currentSpace, readOnly: true, allowEval: false, allowFiles: false, debug: false)
            }
            let client = AgentSocketClient(socketURL: sockURL)
            let connect = try await sendAsync(client, AgentRequest(method: "request_session"))
            let token = try #require(connect.result?["token"]?.stringValue)
            let read = AgentRequest(method: "text", params: ["tab": .string(tab.id.uuidString)], token: token)
            // An allowed site's is in reach, unless its address names no site.
            #expect(try await sendAsync(client, read).ok == !kind.hasPrefix("sandboxed"))
            browser.settings.agentDeniedDomains = ["127.0.0.1"]
            let blocked = try await sendAsync(client, read)
            #expect(blocked.error?.code == "not_found", "read \(blocked.result?["text"]?.stringValue ?? "nothing")")
        }

        /// A file open in a tab is out of reach unless its folder was approved.
        @Test func aFileInATabNeedsApproval() async throws {
            let folder = Scratch.folder.appendingPathComponent("statements-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("statement.html")
            try Data("<!doctype html><title>Statement</title>Balance 9876".utf8).write(to: file)
            let browser = Scratch.browser()
            let (dir, sockURL) = try makeTempSocket()
            defer {
                browser.settings.agentEnabled = false
                for tab in Array(browser.tabs.values) { browser.close(tab) }
                try? FileManager.default.removeItem(at: dir)
                try? FileManager.default.removeItem(at: folder)
            }
            let tab = browser.newTab(file)
            try #require(await eventually { tab.webView?.title == "Statement" })
            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            let client = AgentSocketClient(socketURL: sockURL)
            for approved in [false, true] {
                server.approvalHandler = { _ in
                    AgentApprovalDecision(approved: true, scope: .currentSpace, readOnly: true, allowEval: false, allowFiles: approved, debug: false)
                }
                let connect = try await sendAsync(client, AgentRequest(method: "request_session", params: ["allowFiles": .array([.string(folder.path)])]))
                let token = try #require(connect.result?["token"]?.stringValue)
                let tabs = try await sendAsync(client, AgentRequest(method: "tabs", token: token))
                let listed = String(describing: tabs.result)
                #expect(listed.contains("statement.html") == approved, "\(listed)")
                for method in ["text", "snapshot", "screenshot"] {
                    let read = try await sendAsync(client, AgentRequest(method: method, params: ["tab": .string(tab.id.uuidString)], token: token))
                    #expect(read.ok == approved, "\(method): \(String(describing: read.error))")
                    if !approved { #expect(read.error?.code == "not_found", "\(method)") }
                }
                _ = try await sendAsync(client, AgentRequest(method: "disconnect", token: token))
            }
        }

        @Test func tabsOnABlockedDomainAreOutOfReach() async throws {
            // A tab already on a blocked domain, in a space the session may use,
            // used to be listed, read and clicked in like any other.
            let bank = "<!doctype html><title>Bank</title><h1>Balance 1234</h1><a id=\"file\" href=\"/statement.zip\" download>Statement</a>"
            let export = """
            <!doctype html><title>Export</title><a id="blob" download="export.csv">Export</a>
            <a id="redirect" href="/redirect" download>Redirected</a>
            <script>document.getElementById('blob').href = URL.createObjectURL(new Blob(['a,b\\n'], {type: 'text/csv'}))</script>
            """
            // Two sites: localhost gets blocked, 127.0.0.1 stays allowed.
            let statementHits = AtomicCounter()
            let bankSite = try LiveTestHTTPServer(routes: [
                "/bank": (200, "text/html; charset=utf-8", Data(bank.utf8), 0),
                "/statement.zip": (200, "application/zip", Data("PK".utf8), 0),
            ], headers: [
                "/statement.zip": ["Content-Disposition": "attachment; filename=\"statement.zip\""],
            ], onRequest: { path in
                if path == "/statement.zip" { statementHits.increment() }
            })
            defer { bankSite.stop() }
            let blocked = "http://localhost:\(bankSite.port)"
            let http = try LiveTestHTTPServer(routes: [
                "/export": (200, "text/html; charset=utf-8", Data(export.utf8), 0),
                "/redirect": (302, "text/plain", Data(), 0),
            ], headers: [
                "/redirect": ["Location": blocked + "/statement.zip"],
            ])
            defer { http.stop() }

            let browser = Scratch.browser()
            let (dir, sockURL) = try makeTempSocket()
            defer {
                browser.settings.agentEnabled = false
                browser.settings.agentDeniedDomains = []
                try? FileManager.default.removeItem(at: dir)
                for tab in Array(browser.tabs.values) { browser.close(tab) }
                browser.downloads.items.compactMap(\.destination).forEach { try? FileManager.default.removeItem(at: $0) }
            }
            let bankTab = browser.newTab(URL(string: blocked + "/bank")!)
            let bankView = try #require(bankTab.webView)
            try #require(await eventually { bankView.url?.path == "/bank" && !bankView.isLoading })

            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .currentSpace, readOnly: false, allowEval: false, allowFiles: false, debug: false)
            }
            let client = AgentSocketClient(socketURL: sockURL)
            let connect = try await sendAsync(client, AgentRequest(method: "request_session"))
            let token = try #require(connect.result?["token"]?.stringValue)
            let sessionID = try #require(UUID(uuidString: connect.result?["sessionId"]?.stringValue ?? ""))
            let bankID = bankTab.id.uuidString
            func listed() async throws -> Set<String> {
                let tabs = try await sendAsync(client, AgentRequest(method: "tabs", token: token))
                return Set((tabs.result?["tabs"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue })
            }

            // Listed until its domain is blocked, which a running session follows at once.
            let before = try await listed()
            #expect(before.contains(bankID))
            browser.settings.agentDeniedDomains = ["localhost"]
            let after = try await listed()
            #expect(!after.contains(bankID))

            // Every way to it finds nothing, as for a tab out of scope.
            let probes: [(String, [String: JSONValue])] = [
                ("snapshot", ["tab": .string(bankID)]),
                ("text", ["tab": .string(bankID)]),
                ("click", ["tab": .string(bankID), "target": .string("#file")]),
                ("cookies", ["tab": .string(bankID)]),
                ("tab", ["id": .string(bankID)]),
                ("snapshot", ["tab": .string(String(bankID.prefix(8)))]),
            ]
            for (method, params) in probes {
                let response = try await sendAsync(client, AgentRequest(method: method, params: params, token: token))
                #expect(response.error?.code == "not_found", "\(method) \(params)")
            }
            let spaces = try await sendAsync(client, AgentRequest(method: "spaces", token: token))
            let space = try #require(browser.space(bankTab.spaceID))
            let counted = spaces.result?["spaces"]?.arrayValue?.first { $0["id"]?.stringValue == space.id.uuidString }?["tabCount"]?.intValue
            #expect(counted == space.allTabIDs.count - 1)

            // `open` never takes the blocked tab over, though it's the one selected.
            let opened = try await sendAsync(client, AgentRequest(method: "open", params: ["url": .string(http.baseURL + "/export")], token: token))
            try #require(opened.ok)
            let agentID = try #require(opened.result?["tab"]?["id"]?.stringValue)
            #expect(agentID != bankID)
            #expect(bankView.url?.host() == "localhost")
            let agentTab = try #require(browser.tabs.values.first { $0.id.uuidString == agentID })
            let agentView = try #require(agentTab.webView)

            // A file the page makes itself still saves: it asks no site for anything.
            let exported = try await sendAsync(client, AgentRequest(method: "click", params: ["target": .string("#blob")], token: token))
            #expect(exported.ok)
            #expect(await eventually { browser.downloads.items.contains { $0.filename == "export.csv" && $0.state == .finished } })

            // A `download` link that redirects to the blocked domain gets nothing
            // from it: WebKit hands a redirect to another site back as a
            // navigation, which the policy stops, and the download fails.
            let redirected = try await sendAsync(client, AgentRequest(method: "click", params: ["target": .string("#redirect")], token: token))
            #expect(redirected.ok)
            #expect(await eventually { browser.downloads.items.contains { $0.filename == "redirect" && $0.state == .failed } })
            #expect(statementHits.count == 0)

            // A `wait` already running stops as soon as its tab's domain is
            // blocked, rather than going on looking at the page.
            var waitChecked = false
            server.onWaitCheckForTesting = { waitChecked = true }
            let waiting = Task.detached {
                try client.send(AgentRequest(method: "wait", params: ["kind": .string("text"), "value": .string("never shown"),
                                                                      "timeout": .double(20)], token: token), timeout: 30)
            }
            try #require(await eventually { waitChecked })
            browser.settings.agentDeniedDomains = ["localhost", "127.0.0.1"]
            let waited = try await waiting.value
            #expect(waited.error?.code == "policy_blocked")
            server.onWaitCheckForTesting = nil
            browser.settings.agentDeniedDomains = ["localhost"]

            // The agent's own tab, taken to a blocked domain while paused: commands
            // for it stop, rather than moving on to another of your tabs.
            server.pause(sessionID: sessionID)
            agentView.load(URLRequest(url: URL(string: blocked + "/bank")!))
            try #require(await eventually { agentView.url?.path == "/bank" && !agentView.isLoading })
            server.resume(sessionID: sessionID)
            let stranded = try await sendAsync(client, AgentRequest(method: "snapshot", token: token))
            #expect(stranded.error?.code == "policy_blocked")
            // Its dialogs are yours, even with a rule armed for the next one.
            let armed = try await sendAsync(client, AgentRequest(method: "dialog", params: ["action": .string("accept")], token: token))
            #expect(armed.ok)
            #expect(server.handleDialog(kind: "confirm", message: "Transfer?", defaultText: nil, tab: agentTab, in: browser) == nil)

            // The page there can't fetch from its blocked domain through a
            // `download` link, which used to skip the policy. A file it makes
            // itself, and a download in your own tab, go ahead as before.
            let agentController = try #require(agentTab.controller)
            let fetched = await agentController.webView(agentView, decidePolicyFor: DownloadLinkAction(blocked + "/statement.zip"),
                                                        preferences: WKWebpagePreferences()).0
            #expect(fetched == .cancel)
            let madeThere = await agentController.webView(agentView, decidePolicyFor: DownloadLinkAction("blob:\(blocked)/\(UUID().uuidString)"),
                                                          preferences: WKWebpagePreferences()).0
            #expect(madeThere == .download)
            let yourController = try #require(bankTab.controller)
            let yours = await yourController.webView(bankView, decidePolicyFor: DownloadLinkAction(blocked + "/statement.zip"),
                                                     preferences: WKWebpagePreferences()).0
            #expect(yours == .download)

            // `open` then starts a tab of its own, leaving that page where it is.
            let reopened = try await sendAsync(client, AgentRequest(method: "open", params: ["url": .string(http.baseURL + "/export")], token: token))
            #expect(reopened.ok)
            #expect(reopened.result?["tab"]?["id"]?.stringValue != agentID)
            #expect(agentView.url?.host() == "localhost")
        }
    }
}

/// A click on a link with `download`, as WebKit hands it to Hop: only what
/// `TabController` asks of it.
private final class DownloadLinkAction: WKNavigationAction {
    private let link: URL

    init(_ address: String) {
        link = URL(string: address)!
        super.init()
    }

    override var request: URLRequest { URLRequest(url: link) }
    override var shouldPerformDownload: Bool { true }
    override var navigationType: WKNavigationType { .linkActivated }
    /// None named: Hop takes it as the page's own frame.
    override var targetFrame: WKFrameInfo? { nil }
    /// Nor what WebKit says of who's behind it. One made here has nothing of
    /// WebKit's inside, and asking that crashes on macOS 26.
    override func value(forKey key: String) -> Any? {
        ["sourceFrame", "_isUserInitiated"].contains(key) ? nil : super.value(forKey: key)
    }
}
