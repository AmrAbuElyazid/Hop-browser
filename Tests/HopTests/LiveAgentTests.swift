import Darwin
import Foundation
import HopAgent
import PDFKit
import SwiftUI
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

            // Changed during the session, and kept the way Hop 0.7.12 wrote bücher.example.
            browser.settings.agentDeniedDomains = ["b%c3%bccher.example", "https://vault.example"]
            for page in ["https://bücher.example/", "https://xn--bcher-kva.example/", "https://vault.example/"] {
                let blocked = try await sendAsync(client, AgentRequest(method: "open", params: ["url": .string(page)], token: rwToken))
                #expect(blocked.error?.code == "policy_blocked", "\(page)")
            }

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

            func value(_ expression: String, is expected: JSONValue) -> (String, [String: JSONValue], JSONValue?) {
                ("eval", ["expression": .string(expression)], expected)
            }
            // What `eval` finds shows that the command before it did as told.
            let answered: [(String, [String: JSONValue], JSONValue?)] = [
                ("snapshot", [:], nil),
                ("snapshot", ["interactiveOnly": .bool(true), "compact": .bool(true), "maxDepth": .int(6)], nil),
                ("snapshot", ["selector": .string("#name")], nil),
                ("text", [:], nil),
                ("text", ["selector": .string("#p")], nil),
                ("hover", ["target": .string("#b")], nil),
                value("document.getElementById('b').dataset.seen", is: .string("1")),
                ("fill", ["target": .string("#name"), "value": .string("Ada")], nil),
                value("document.getElementById('name').value", is: .string("Ada")),
                ("fill", ["target": .string("#name"), "value": .string("")], nil),
                ("type", ["text": .string("Grace")], nil),
                value("document.getElementById('name').value", is: .string("Grace")),
                ("select", ["target": .string("#pick"), "value": .string("b")], nil),
                value("document.getElementById('pick').value", is: .string("b")),
                ("check", ["target": .string("#tick")], nil),
                value("document.getElementById('tick').checked", is: .bool(true)),
                ("check", ["target": .string("#tick"), "checked": .bool(false)], nil),
                value("document.getElementById('tick').checked", is: .bool(false)),
                ("scroll", ["direction": .string("down"), "amount": .int(300)], nil),
                value("String(Math.round(scrollY))", is: .string("300")),
                ("console", [:], nil),
                ("console", ["level": .string("error"), "clear": .bool(true)], nil),
                ("console", [:], nil),
                ("network", ["failedOnly": .bool(true), "clear": .bool(true)], nil),
                ("network", [:], nil),
                ("list_tools", [:], nil),
                ("call_tool", ["name": .string("search"), "arguments": .object(["q": .string("hop")])], nil),
                value("document.querySelector('[name=q]').value", is: .string("hop")),
            ]
            let refused: [(String, [String: JSONValue])] = [
                ("call_tool", ["name": .string("none")]),
                ("hover", ["target": .string("#nowhere")]),
                ("hover", [:]), ("hover", ["target": .string("")]),
                ("fill", ["target": .string("#name")]), ("fill", ["target": .string(""), "value": .string("x")]),
                ("type", [:]),
                ("select", ["value": .string("b")]), ("select", ["target": .string(""), "value": .string("b")]),
                ("check", [:]), ("check", ["target": .string("")]),
                ("scroll", [:]), ("scroll", ["direction": .string("sideways")]),
                ("call_tool", [:]), ("call_tool", ["name": .string("")]),
            ]
            for (method, params, expected, isAnswered) in answered.map({ ($0.0, $0.1, $0.2, true) }) + refused.map({ ($0.0, $0.1, nil, false) }) {
                let one = try await live(method, params)
                let other = await headless.handle(AgentRequest(method: method, params: params))
                #expect(one.ok == isAnswered, "\(method) \(params)")
                #expect(other.ok == isAnswered, "\(method) \(params)")
                #expect(one.error == other.error, "\(method) \(params)")
                #expect(Self.withoutTimes(one.result) == Self.withoutTimes(other.result), "\(method) \(params)")
                if let expected { #expect(one.result?["value"] == expected, "\(params)") }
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
            for method in ["hover", "fill", "type", "select", "check", "scroll", "eval", "call_tool"] {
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

        /// An agent's `open` goes to the tab it names, else the one it opened
        /// and used last, else a new one: never to yours for being in front.
        @Test(arguments: [AgentLiveScope.currentSpace, .allSpaces])
        func anAgentOpensPagesInItsOwnTab(scope: AgentLiveScope) async throws {
            let pages = ["/mine", "/one", "/two", "/three", "/four"]
            let http = try LiveTestHTTPServer(routes: Dictionary(uniqueKeysWithValues: pages.map {
                ($0, (200, "text/html", Data("<!doctype html><title>\($0)</title>".utf8), 0))
            }))
            let browser = Scratch.browser()
            let (dir, sockURL) = try makeTempSocket()
            defer {
                http.stop()
                browser.settings.agentEnabled = false
                browser.closePeek()
                for tab in Array(browser.tabs.values) { browser.close(tab) }
                try? FileManager.default.removeItem(at: dir)
            }
            let yours = browser.newTab(try #require(URL(string: http.baseURL + "/mine")))
            #expect(await eventually { yours.webView?.title == "/mine" })
            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: scope, readOnly: false, allowEval: false, allowFiles: false, debug: false)
            }
            let client = AgentSocketClient(socketURL: sockURL)
            let connected = try await sendAsync(client, AgentRequest(method: "request_session"))
            let token = try #require(connected.result?["token"]?.stringValue)
            func send(_ method: String, _ params: [String: JSONValue] = [:]) async throws -> AgentResponse {
                try await sendAsync(client, AgentRequest(method: method, params: params, token: token))
            }
            func open(_ path: String, _ params: [String: JSONValue] = [:]) async throws -> String? {
                let url = JSONValue.string(http.baseURL + path)
                return try await send("open", params.merging(["url": url]) { $1 }).result?["tab"]?["id"]?.stringValue
            }

            // Reading your tab, named or not, doesn't make it the agent's; nor
            // does a link you open from it. And a page you have in Peek stays.
            #expect(try await send("snapshot").ok)
            #expect(try await send("snapshot", ["tab": .string(yours.id.uuidString)]).ok)
            let link = browser.newTab(nil, select: false)
            server.didAdoptPopup(link, opener: yours, in: browser)
            #expect(link.usedByAgent)
            browser.peek(try #require(URL(string: http.baseURL + "/two")), from: yours)
            let peek = try #require(browser.peek)
            let first = try #require(try await open("/one"))
            #expect(first != yours.id.uuidString && first != link.id.uuidString)
            #expect(browser.peek === peek && browser.selectedTab === yours)

            // It goes on there, after reading yours again too.
            #expect(try await open("/two") == first)
            #expect(try await send("snapshot", ["tab": .string(yours.id.uuidString)]).ok)
            #expect(try await open("/three") == first)
            #expect(yours.webView?.title == "/mine")

            // Of two of its own, the one it used last.
            let second = try #require(try await open("/one", ["newTab": .bool(true)]))
            #expect(second != first)
            #expect(try await open("/two") == second)
            #expect(try await send("snapshot", ["tab": .string(first)]).ok)
            #expect(try await open("/four") == first)

            // Named, it goes to yours, that once.
            #expect(try await open("/one", ["tab": .string(yours.id.uuidString)]) == yours.id.uuidString)
            #expect(yours.webView?.title == "/one")
            #expect(try await open("/two") == first)
            #expect(try await send("open", ["url": .string(http.baseURL + "/one"), "tab": .string(UUID().uuidString)]).error?.code == "not_found")

            // One of its own that was closed and that you bring back is yours.
            browser.closePeek()
            browser.close(try #require(browser.tabs.values.first { $0.id.uuidString == first }))
            browser.reopenClosed()
            #expect(browser.selectedTab?.id.uuidString == first)
            #expect(try await open("/three") == second)
            // So is one you pin.
            let pin = try #require(browser.tabs.values.first { $0.id.uuidString == second })
            browser.togglePin(pin)
            let third = try #require(try await open("/four"))
            #expect(third != first && third != second && third != yours.id.uuidString)
            #expect(pin.url?.path() == "/three")
            #expect(browser.tabs.values.first { $0.id.uuidString == first }?.url?.path() == "/two")
        }

        /// A page of yours with something typed in it, and an agent let into your spaces that has used it.
        @MainActor private final class Draft {
            let http: LiveTestHTTPServer
            let page: LinkPage
            let address: URL
            let server: LiveAgentServer
            let client: AgentSocketClient
            let token: String
            private let tests: LiveAgentTests
            private let dir: URL
            var tab: BrowserTab { page.tab }
            var browser: Browser { page.browser }
            var asks: Bool { page.window.attachedSheet != nil }
            var isKept: Bool { browser.tabs[tab.id] === tab && tab.webView === page.webView && page.webView.title == "Draft" }

            init(_ tests: LiveAgentTests, scope: AgentLiveScope = .currentSpace) async throws {
                let draft = """
                <!doctype html><title>TITLE</title><style>body { margin: 0 } a { display: block; height: 36px }</style>
                <a id="row" href="#" onclick="return false">something</a><a id="link" href="/one">link</a>
                <a id="later" href="#" onclick="setTimeout(() => { location.href = '/one' }, 900); return false">later</a>
                <script>
                window.asked = 0
                addEventListener('beforeunload', (e) => { asked += 1; e.preventDefault(); e.returnValue = '' })
                </script>
                """
                self.tests = tests
                http = try LiveTestHTTPServer(routes: [
                    "/draft": (200, "text/html", Data(draft.replacing("TITLE", with: "Draft").utf8), 0),
                    "/loading": (200, "text/html", Data((draft.replacing("TITLE", with: "Loading") + "<img src='/picture'>").utf8), 0),
                    "/picture": (200, "image/png", Data(), 4000),
                    "/one": (200, "text/html", Data("<!doctype html><title>One</title>".utf8), 0),
                ])
                address = try #require(URL(string: http.baseURL + "/draft"))
                page = try await LinkPage(address, rows: ["row", "link", "later"], visible: true)
                let (dir, sockURL) = try tests.makeTempSocket()
                self.dir = dir
                client = AgentSocketClient(socketURL: sockURL)
                // A page asks once you've done something on it.
                try await page.click("row")
                _ = try await page.webView.callAsyncJavaScript("await new Promise((done) => setTimeout(done, 100))", contentWorld: .defaultClient)
                page.browser.library.liveAgentSocketOverride = sockURL
                page.browser.settings.agentEnabled = true
                server = try #require(page.browser.liveAgentServer)
                server.approvalHandler = { _ in
                    AgentApprovalDecision(approved: true, scope: scope, readOnly: false, allowEval: false, allowFiles: false, debug: false)
                }
                let connected = try await tests.sendAsync(client, AgentRequest(method: "request_session"))
                token = try #require(connected.result?["token"]?.stringValue)
                if scope != .agentSpace {
                    #expect(try await tests.sendAsync(client, request("snapshot")).ok)
                }
            }

            func close() {
                http.stop()
                browser.settings.agentEnabled = false
                page.close()
                try? FileManager.default.removeItem(at: dir)
            }

            /// A command for this tab.
            func request(_ method: String, _ params: [String: JSONValue] = [:]) -> AgentRequest {
                AgentRequest(method: method, params: params.merging(["tab": .string(tab.id.uuidString)]) { $1 }, token: token)
            }

            /// Answers the question that's up.
            func answer(_ response: NSApplication.ModalResponse) {
                if let sheet = page.window.attachedSheet { page.window.endSheet(sheet, returnCode: response) }
            }

            /// The page is busy, and answers nothing until then.
            func hangs(_ seconds: Double) {
                page.webView.evaluateJavaScript("const until = Date.now() + \(seconds * 1000); while (Date.now() < until) {}", completionHandler: nil)
            }

            /// Whether it's still there once it has asked this many times.
            func isKept(afterAsking times: Int) async -> Bool {
                var asked = 0
                let hasAsked = await tests.eventually(.seconds(6)) {
                    page.webView.evaluateJavaScript("window.asked", in: nil, in: .page) { asked = (try? $0.get()) as? Int ?? asked }
                    return asked >= times || !isKept
                }
                let leaves = await tests.eventually(.milliseconds(500)) { !isKept }
                return hasAsked && !leaves && asked == times
            }
        }

        /// A page that asks before it's left or closed stays when an agent's
        /// command would take it away, and you aren't asked.
        @Test func anAgentsCommandsKeepAPageThatAsks() async throws {
            let draft = try await Draft(self)
            defer { draft.close() }
            let one = JSONValue.string(draft.http.baseURL + "/one")
            let commands = [draft.request("goto", ["url": one]), draft.request("open", ["url": one]),
                            draft.request("reload"), draft.request("close")]
            func allFail(_ when: String) async throws {
                for command in commands {
                    let reply = try await sendAsync(draft.client, command)
                    #expect(reply.error?.code == "navigation_failed", "\(command.method), \(when)")
                    #expect(!draft.asks && draft.isKept, "\(command.method), \(when)")
                    #expect(await eventually(.seconds(2)) { draft.tab.url == draft.address && !draft.page.webView.isLoading }, "\(command.method), \(when)")
                }
            }
            try await allFail("in front")
            #expect(try await sendAsync(draft.client, draft.request("dialog", ["action": .string("accept")])).ok)
            try await allFail("told to accept a dialog")
            draft.tab.controller?.dialogsStopped = true
            try await allFail("with its dialogs stopped")
            draft.page.window.orderOut(nil)
            try await allFail("out of sight")
        }

        /// One that's busy, and asks after the agent has given up, stays too.
        @Test(arguments: ["goto", "close"])
        func aPageThatAsksTooLateStays(command: String) async throws {
            let draft = try await Draft(self)
            defer { draft.close() }
            draft.page.window.orderOut(nil)
            draft.hangs(2.5)
            let request = draft.request(command, ["url": .string(draft.http.baseURL + "/one"), "timeout": .double(1)])
            if command == "close" {
                await #expect(throws: AgentError.self) { try await sendAsync(draft.client, request, timeout: 1) }
            } else {
                #expect(try await sendAsync(draft.client, request).error?.code == "timeout")
            }
            #expect(await draft.isKept(afterAsking: 1))
            #expect(draft.tab.closing == nil)
        }

        /// One with nothing to ask goes, though it could have.
        @Test func anAgentClosesAPageThatDoesntAsk() async throws {
            let draft = try await Draft(self)
            defer { draft.close() }
            let other = draft.browser.newTab(try #require(URL(string: draft.http.baseURL + "/one")), select: false)
            #expect(await eventually { other.webView?.title == "One" })
            _ = try await other.webView?.callAsyncJavaScript("onbeforeunload = () => undefined", contentWorld: .page)
            #expect(try await sendAsync(draft.client, AgentRequest(method: "close", params: ["id": .string(other.id.uuidString)], token: draft.token)).ok)
            #expect(draft.browser.tabs[other.id] == nil)
        }

        /// A page an agent has used, leaving by itself (after a click, say):
        /// you're asked, and out of sight it stays, however late that is.
        @Test func aPageAnAgentUsedDoesntLeaveUnasked() async throws {
            let draft = try await Draft(self)
            defer { draft.close() }
            try await draft.page.click("later")
            #expect(await eventually { draft.asks })
            draft.answer(.alertSecondButtonReturn)
            #expect(await draft.isKept(afterAsking: 1))

            try await draft.page.click("later")
            draft.page.window.orderOut(nil)
            _ = try await sendAsync(draft.client, AgentRequest(method: "disconnect", token: draft.token))
            #expect(await draft.isKept(afterAsking: 2))
        }

        /// Leaving or closing it yourself is up to you, whatever an agent is
        /// doing or has been told.
        @Test func anAgentHasNoSayWhenYouLeaveOrClose() async throws {
            let draft = try await Draft(self)
            defer { draft.close() }
            #expect(try await sendAsync(draft.client, draft.request("dialog", ["action": .string("accept")])).ok)
            let waits = Task { try await sendAsync(draft.client, draft.request("wait", ["kind": .string("ms"), "value": .string("6000")])) }
            defer { waits.cancel() }

            draft.browser.askToClose(draft.tab)
            #expect(await eventually { draft.asks })
            draft.answer(.alertSecondButtonReturn)
            #expect(await eventually { draft.tab.closing == nil })
            #expect(draft.isKept)

            // With its dialogs stopped you're still asked, not kept there.
            draft.tab.controller?.dialogsStopped = true
            try await draft.page.click("link")
            #expect(await eventually { draft.asks })
            draft.answer(.alertFirstButtonReturn)
            #expect(await eventually { draft.page.webView.title == "One" })
        }

        /// Nor when you leave the page it went to, before that has all loaded.
        @Test func leavingAPageAnAgentIsStillLoadingAsksYou() async throws {
            let draft = try await Draft(self)
            defer { draft.close() }
            draft.browser.load(try #require(URL(string: draft.http.baseURL + "/one")), in: draft.tab)
            #expect(await eventually { draft.asks })
            draft.answer(.alertFirstButtonReturn)
            #expect(await eventually { draft.page.webView.title == "One" })
            let goes = Task { try await sendAsync(draft.client, draft.request("goto", ["url": .string(draft.http.baseURL + "/loading")])) }
            #expect(await eventually { draft.page.webView.title == "Loading" })
            try await draft.page.click("row")
            try await draft.page.click("link")
            #expect(await eventually(.seconds(3)) { draft.asks })
            draft.answer(.alertSecondButtonReturn)
            #expect(try await goes.value.ok)
            #expect(draft.page.webView.title == "Loading")
        }

        /// A page that's no longer the agent's to close, by the time it could, stays.
        @Test func anAgentDoesntCloseAPageOutOfItsReach() async throws {
            let draft = try await Draft(self)
            defer { draft.close() }
            let other = draft.browser.newTab(try #require(URL(string: draft.http.baseURL + "/one")), select: false)
            #expect(await eventually { other.webView?.title == "One" })
            _ = try await other.webView?.callAsyncJavaScript("onbeforeunload = () => undefined", contentWorld: .page)
            other.webView?.evaluateJavaScript("const until = Date.now() + 1000; while (Date.now() < until) {}", completionHandler: nil)
            let closes = Task { try await sendAsync(draft.client, AgentRequest(method: "close", params: ["id": .string(other.id.uuidString)], token: draft.token)) }
            #expect(await eventually { other.closing != nil })
            draft.browser.settings.agentDeniedDomains = ["127.0.0.1"]
            #expect(try await !closes.value.ok)
            #expect(draft.browser.tabs[other.id] === other && other.closing == nil)
        }

        /// You close a tab that an agent is trying to: you're asked.
        @Test func closingATabAnAgentIsClosingAsksYou() async throws {
            let draft = try await Draft(self)
            defer { draft.close() }
            draft.hangs(2)
            let closes = Task { try await sendAsync(draft.client, draft.request("close")) }
            #expect(await eventually { draft.tab.closing != nil })
            try await Task.sleep(for: .milliseconds(1100))
            draft.browser.askToClose(draft.tab)
            #expect(try await closes.value.error?.code == "navigation_failed")
            #expect(await eventually { draft.asks })
            #expect(draft.isKept)
            draft.answer(.alertFirstButtonReturn)
            #expect(await eventually { draft.browser.tabs[draft.tab.id] == nil })
        }

        /// You're asked once, though the agent and you both had the page asked.
        @Test func stayingOnATabAnAgentIsClosingAsksOnce() async throws {
            let draft = try await Draft(self)
            defer { draft.close() }
            draft.hangs(2)
            let closes = Task { try await sendAsync(draft.client, draft.request("close")) }
            #expect(await eventually { draft.tab.closing != nil })
            draft.browser.askToClose(draft.tab)
            #expect(try await closes.value.error?.code == "navigation_failed")
            #expect(await eventually(.seconds(5)) { draft.asks })
            draft.answer(.alertSecondButtonReturn)
            #expect(await draft.isKept(afterAsking: 2))
            #expect(!draft.asks)

            // The next time you close or leave it, it asks as ever.
            draft.browser.askToClose(draft.tab)
            #expect(await eventually { draft.asks })
            draft.answer(.alertSecondButtonReturn)
            #expect(await eventually { !draft.asks })
            try await draft.page.click("link")
            #expect(await eventually { draft.asks })
        }

        /// You send a tab an agent has used elsewhere from out of sight: it
        /// comes to the front to ask, and stays if it can't.
        @Test func aPageYouSendElsewhereOutOfSightAsksInFront() async throws {
            let draft = try await Draft(self)
            defer { draft.close() }
            let one = try #require(URL(string: draft.http.baseURL + "/one"))
            draft.browser.newTab(try #require(URL(string: "about:blank")))
            draft.page.window.orderOut(nil)
            #expect(try await sendAsync(draft.client, draft.request("goto", ["url": .string(one.absoluteString)])).error?.code == "navigation_failed")
            #expect(draft.isKept && draft.browser.selectedTab !== draft.tab)

            draft.browser.load(one, in: draft.tab)
            #expect(draft.browser.selectedTab === draft.tab)
            #expect(await draft.isKept(afterAsking: 2))

            // Also when an agent tries to send it somewhere just then.
            draft.browser.load(one, in: draft.tab)
            #expect(try await sendAsync(draft.client, draft.request("goto", ["url": .string(draft.address.absoluteString)])).error?.code == "navigation_failed")
            #expect(!draft.asks)
            draft.page.window.orderFront(nil)
            #expect(await eventually { draft.asks })
            draft.answer(.alertFirstButtonReturn)
            #expect(await eventually(.seconds(5)) { draft.page.webView.title == "One" })
        }

        /// You leave a busy page that an agent is trying to close: you're still asked.
        @Test func leavingAPageAnAgentIsClosingAsksYou() async throws {
            let draft = try await Draft(self)
            defer { draft.close() }
            draft.hangs(1.5)
            let closes = Task { try await sendAsync(draft.client, draft.request("close")) }
            #expect(await eventually { draft.tab.closing != nil })
            draft.browser.load(try #require(URL(string: draft.http.baseURL + "/one")), in: draft.tab)
            #expect(try await closes.value.error?.code == "navigation_failed")
            #expect(await eventually(.seconds(4)) { draft.asks })
            draft.answer(.alertFirstButtonReturn)
            #expect(await eventually(.seconds(5)) { draft.page.webView.title == "One" })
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

        /// Connects `count` agents, each approved for `scope`.
        private func connect(_ count: Int, to server: LiveAgentServer, with client: AgentSocketClient,
                             scope: AgentLiveScope, readOnly: Bool = false, evalAndDebug: Bool = false) async throws -> [(token: String, id: UUID)] {
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: scope, readOnly: readOnly, allowEval: evalAndDebug, allowFiles: false, debug: evalAndDebug)
            }
            var agents: [(token: String, id: UUID)] = []
            for _ in 0..<count {
                let reply = try await sendAsync(client, AgentRequest(method: "request_session"))
                agents.append((try #require(reply.result?["token"]?.stringValue),
                               try #require(reply.result?["sessionId"]?.stringValue.flatMap(UUID.init(uuidString:)))))
            }
            return agents
        }

        /// "Pause for me" says you have control of the tab, so no agent may go
        /// on in it: not one that used it earlier, nor one that comes to it now.
        @Test(arguments: [AgentLiveScope.agentSpace, .currentSpace, .allSpaces])
        func pauseHoldsEveryAgentOnTheTab(scope: AgentLiveScope) async throws {
            let page = "<!doctype html><title>0</title><button id=\"b\" onclick=\"document.title = +document.title + 1\">b</button>"
            let http = try LiveTestHTTPServer(routes: ["/": (200, "text/html", Data(page.utf8), 0)])
            let browser = Scratch.browser()
            let (dir, sockURL) = try makeTempSocket()
            defer {
                http.stop()
                browser.settings.agentEnabled = false
                for tab in Array(browser.tabs.values) { browser.close(tab) }
                try? FileManager.default.removeItem(at: dir)
            }
            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            server.pauseWaitTimeoutSeconds = 0.2
            let client = AgentSocketClient(socketURL: sockURL)
            let agents = try await connect(3, to: server, with: client, scope: scope)
            let opened = try await sendAsync(client, AgentRequest(method: "open", params: ["url": .string(http.baseURL + "/"), "newTab": .bool(true)], token: agents[0].token))
            let id = try #require(opened.result?["tab"]?["id"]?.stringValue)
            let tab = try #require(browser.tabs.values.first { $0.id.uuidString == id })
            let title = { tab.webView?.title }
            func click(_ agent: Int) async throws -> AgentResponse {
                try await sendAsync(client, AgentRequest(method: "click", params: ["tab": .string(id), "target": .string("#b")], token: agents[agent].token))
            }
            #expect(try await click(0).ok)
            #expect(try await click(1).ok)
            try #require(await eventually { title() == "2" })
            #expect(server.agents(on: tab, in: browser)?.sessions.map(\.id) == [agents[0].id, agents[1].id])

            server.pauseAgents(on: tab, in: browser)
            let shown = try #require(server.agents(on: tab, in: browser))
            #expect(shown.paused)
            #expect(shown.sessions.map(\.id) == [agents[0].id, agents[1].id])
            for agent in agents.indices {
                #expect(try await click(agent).error?.code == "paused", "agent \(agent)")
            }
            // The third never used the tab, so it isn't paused, but this one is yours.
            #expect(server.sessions.filter { !$0.paused }.map(\.id) == [agents[2].id])
            let short = String(id.prefix(8))
            for method in ["text", "snapshot", "screenshot", "close", "show", "reload"] {
                let reply = try await sendAsync(client, AgentRequest(method: method, params: ["tab": .string(short)], token: agents[2].token))
                #expect(reply.error?.code == "paused", "\(method): \(String(describing: reply.error))")
            }
            let tabs = try await sendAsync(client, AgentRequest(method: "tabs", token: agents[2].token))
            #expect(tabs.ok && !String(describing: tabs.result).contains(id))
            #expect(title() == "2")

            server.resumeAgents(on: tab, in: browser)
            for agent in agents.indices { #expect(try await click(agent).ok, "agent \(agent)") }
            #expect(await eventually { title() == "5" })

            // Stop ends the ones that used the tab, all three by now.
            server.stopAgents(on: tab, in: browser)
            #expect(server.sessions.isEmpty)
            #expect(server.agents(on: tab, in: browser) == nil)
        }

        /// While you type in a tab you've paused, another agent in the same
        /// space works behind it: it can't bring its own tab to the front.
        @Test func aPausedTabStaysInFront() async throws {
            let http = try LiveTestHTTPServer(routes: ["/": (200, "text/html", Data("<!doctype html><title>Page</title><input autofocus>".utf8), 0)])
            let browser = Scratch.browser()
            let (dir, sockURL) = try makeTempSocket()
            defer {
                http.stop()
                browser.settings.agentEnabled = false
                for tab in Array(browser.tabs.values) { browser.close(tab) }
                try? FileManager.default.removeItem(at: dir)
            }
            let first = browser.newTab(URL(string: http.baseURL + "/"))
            let yours = browser.newTab(URL(string: http.baseURL + "/"))
            let otherSpace = browser.createSpace(name: "Other", tint: .blue, profileID: browser.currentSpace.profileID)
            browser.select(yours)
            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            let client = AgentSocketClient(socketURL: sockURL)
            let agents = try await connect(2, to: server, with: client, scope: .allSpaces)
            #expect(try await sendAsync(client, AgentRequest(method: "text", params: ["tab": .string(yours.id.uuidString)], token: agents[0].token)).ok)
            server.pauseAgents(on: yours, in: browser)

            let other = agents[1].token
            // Without a tab named, a command isn't sent to another of yours instead.
            #expect(try await sendAsync(client, AgentRequest(method: "text", token: other)).error?.code == "paused")
            let opened = try await sendAsync(client, AgentRequest(method: "open", params: ["url": .string(http.baseURL + "/")], token: other))
            let openedID = try #require(opened.result?["tab"]?["id"]?.stringValue)
            #expect(![first.id.uuidString, yours.id.uuidString].contains(openedID))
            #expect(browser.selectedTab === yours)
            #expect(try await sendAsync(client, AgentRequest(method: "tab", params: ["id": .string(first.id.uuidString)], token: other)).ok)
            #expect(browser.selectedTab === yours)
            for (method, params) in [("show", ["tab": JSONValue.string(first.id.uuidString)]), ("space", ["space": .string(otherSpace.id.uuidString)]),
                                     ("split", ["target": .string(http.baseURL + "/")]), ("split", ["target": .string(openedID)])] {
                #expect(try await sendAsync(client, AgentRequest(method: method, params: params, token: other)).error?.code == "paused", "\(method)")
                #expect(browser.selectedTab === yours, "\(method)")
            }

            server.resumeAgents(on: yours, in: browser)
            #expect(try await sendAsync(client, AgentRequest(method: "tab", params: ["id": .string(first.id.uuidString)], token: other)).ok)
            #expect(browser.selectedTab === first)
        }

        /// Pausing one agent on a tab leaves the limits of another that's still working there.
        @Test func blockedDomainsHoldWhileAnotherAgentIsPaused() async throws {
            let bankHits = AtomicCounter()
            let http = try LiveTestHTTPServer(routes: ["/": (200, "text/html", Data("""
                <!doctype html><title>Links</title><a id="bank" href="#" onclick="document.title = 'Clicked'">Bank</a> <a id="next" href="/next">Next</a>
                <script>document.getElementById('bank').href = 'http://localhost:' + location.port + '/bank'</script>
                """.utf8), 0), "/next": (200, "text/html", Data("<!doctype html><title>Next</title>".utf8), 0)],
                                              onRequest: { path in if path == "/bank" { bankHits.increment() } })
            let browser = Scratch.browser()
            let (dir, sockURL) = try makeTempSocket()
            defer {
                http.stop()
                browser.settings.agentEnabled = false
                browser.settings.agentDeniedDomains = []
                for tab in Array(browser.tabs.values) { browser.close(tab) }
                try? FileManager.default.removeItem(at: dir)
            }
            browser.settings.agentDeniedDomains = ["localhost"]
            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            let client = AgentSocketClient(socketURL: sockURL)
            let agents = try await connect(2, to: server, with: client, scope: .currentSpace)
            let opened = try await sendAsync(client, AgentRequest(method: "open", params: ["url": .string(http.baseURL + "/"), "newTab": .bool(true)], token: agents[0].token))
            let id = try #require(opened.result?["tab"]?["id"]?.stringValue)
            let tab = try #require(browser.tabs.values.first { $0.id.uuidString == id })
            #expect(try await sendAsync(client, AgentRequest(method: "text", params: ["tab": .string(id)], token: agents[1].token)).ok)
            let bank = try #require(URL(string: "http://localhost:\(http.port)/bank"))
            // In Settings › Agents, one at a time.
            for (paused, working) in [(agents[0], agents[1]), (agents[1], agents[0])] {
                server.resume(sessionID: working.id)
                server.pause(sessionID: paused.id)
                #expect(server.agents(on: tab, in: browser)?.sessions.map(\.id) == [working.id])
                let verdict = server.policyForNavigation(url: bank, isMainFrame: true, tab: tab, in: browser)
                #expect(throws: AgentError.self) { try verdict?.get() }
                #expect(!server.allowPopup(url: bank, opener: tab, in: browser))
                #expect(server.shouldSuppressPinPeek(for: tab, in: browser))
            }
            // For real, with the second paused: the click lands, and goes nowhere.
            for (target, title) in [("#bank", "Clicked"), ("#next", "Next")] {
                #expect(try await sendAsync(client, AgentRequest(method: "click", params: ["tab": .string(id), "target": .string(target)], token: agents[0].token)).ok)
                #expect(await eventually { tab.webView?.title == title }, "\(target)")
            }
            #expect(bankHits.count == 0)

            // With both paused, the tab is yours, and so is where it goes.
            server.pauseAgents(on: tab, in: browser)
            #expect(server.policyForNavigation(url: bank, isMainFrame: true, tab: tab, in: browser) == nil)
        }

        /// A window opened from a tab two agents use is held with it, and only
        /// the agent that opened it moves there.
        @Test func aPopupBelongsToEveryAgentOnItsOpener() async throws {
            let http = try LiveTestHTTPServer(routes: ["/": (200, "text/html", Data("<!doctype html><title>Page</title>".utf8), 0)])
            let browser = Scratch.browser()
            let (dir, sockURL) = try makeTempSocket()
            defer {
                http.stop()
                browser.settings.agentEnabled = false
                for tab in Array(browser.tabs.values) { browser.close(tab) }
                try? FileManager.default.removeItem(at: dir)
            }
            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            let client = AgentSocketClient(socketURL: sockURL)
            let agents = try await connect(2, to: server, with: client, scope: .currentSpace)
            let opened = try await sendAsync(client, AgentRequest(method: "open", params: ["url": .string(http.baseURL + "/"), "newTab": .bool(true)], token: agents[0].token))
            let id = try #require(opened.result?["tab"]?["id"]?.stringValue)
            let opener = try #require(browser.tabs.values.first { $0.id.uuidString == id })
            for agent in [1, 0] {
                #expect(try await sendAsync(client, AgentRequest(method: "text", params: ["tab": .string(id)], token: agents[agent].token)).ok)
            }
            let popup = browser.newTab(URL(string: http.baseURL + "/"), select: false)
            server.didAdoptPopup(popup, opener: opener, in: browser)
            #expect(server.agents(on: popup, in: browser)?.sessions.map(\.id) == agents.map(\.id))
            // One more from the same tab is the same agent's, though it's in the first by now.
            let second = browser.newTab(URL(string: http.baseURL + "/"), select: false)
            server.didAdoptPopup(second, opener: opener, in: browser)
            for (agent, expected) in [(0, second), (1, opener)] {
                let status = try await sendAsync(client, AgentRequest(method: "status", token: agents[agent].token))
                #expect(status.result?["activeTabId"]?.stringValue == expected.id.uuidString, "agent \(agent)")
            }
            server.pauseAgents(on: popup, in: browser)
            #expect(!server.sessions.contains { !$0.paused })
        }

        /// A browser with two agents in it, for what follows. `call` sends one's command.
        private func withTwoAgents(
            _ scope: AgentLiveScope, second: AgentLiveScope? = nil, secondReadOnly: Bool = false, evalAndDebug: Bool = false, held: DispatchSemaphore? = nil, page: String = "<!doctype html><title>Page</title>",
            _ body: @MainActor (_ browser: Browser, _ server: LiveAgentServer, _ site: URL, _ agents: [UUID],
                                _ call: @MainActor (Int, String, [String: JSONValue]) async throws -> AgentResponse) async throws -> Void
        ) async throws {
            let http = try LiveTestHTTPServer(routes: ["/": (200, "text/html", Data(page.utf8), 0), "/slow": (200, "text/plain", Data("slow".utf8), 300),
                                                       "/held": (200, "text/plain", Data("held".utf8), 0)],
                                              onRequest: { path in if path == "/held" { _ = held?.wait(timeout: .now() + 30) } })
            let browser = Scratch.browser()
            let (dir, sockURL) = try makeTempSocket()
            defer {
                http.stop()
                browser.settings.agentEnabled = false
                for tab in Array(browser.tabs.values) { browser.close(tab) }
                try? FileManager.default.removeItem(at: dir)
            }
            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            server.pauseWaitTimeoutSeconds = 0.2
            let client = AgentSocketClient(socketURL: sockURL)
            let agents = try await connect(1, to: server, with: client, scope: scope, evalAndDebug: evalAndDebug)
                + connect(1, to: server, with: client, scope: second ?? scope, readOnly: secondReadOnly, evalAndDebug: evalAndDebug)
            try await body(browser, server, try #require(URL(string: http.baseURL + "/")), agents.map(\.id)) { agent, method, params in
                try await sendAsync(client, AgentRequest(method: method, params: params, token: agents[agent].token))
            }
        }

        private func id(_ tab: BrowserTab) -> [String: JSONValue] { ["tab": .string(tab.id.uuidString)] }

        /// A window another agent's click opens stays behind the tab you've paused.
        @Test func aPopupOpensBehindAPausedTab() async throws {
            let page = "<!doctype html><title>Page</title><a id=\"window\" href=\"/\" target=\"_blank\">Window</a>"
            try await withTwoAgents(.currentSpace, page: page) { browser, server, site, _, call in
                let theirs = browser.newTab(site), yours = browser.newTab(site)
                theirs.webView?.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
                try #require(await eventually { theirs.webView?.title == "Page" && yours.webView?.title == "Page" })
                #expect(try await call(0, "text", id(yours)).ok)
                let click = id(theirs).merging(["target": .string("#window")]) { $1 }
                let before = browser.tabs.count
                server.pauseAgents(on: yours, in: browser)
                #expect(try await call(1, "click", click).ok)
                #expect(await eventually { browser.tabs.count == before + 1 })
                #expect(browser.selectedTab === yours)
                // As ever once it isn't yours alone.
                server.resumeAgents(on: yours, in: browser)
                #expect(try await call(1, "click", click).ok)
                #expect(await eventually { browser.tabs.count == before + 2 })
                #expect(browser.selectedTab !== yours)
            }
        }

        /// A tab you've paused holds the window from any pane of a split.
        @Test func aPausedPaneStaysOnScreen() async throws {
            try await withTwoAgents(.allSpaces) { browser, server, site, _, call in
                let elsewhere = browser.newTab(site), yours = browser.newTab(site), beside = browser.newTab(site)
                browser.openInSplit(beside, beside: yours, placement: .trailing, focusIncoming: true)
                let shown = browser.shownTabs(in: browser.currentSpace)
                #expect(shown == [yours.id, beside.id] && browser.selectedTab === beside)
                let other = browser.createSpace(name: "Other", tint: .blue, profileID: browser.currentSpace.profileID)
                browser.select(beside)
                #expect(try await call(0, "text", id(yours)).ok)
                server.pauseAgents(on: yours, in: browser)
                for (method, params) in [("show", id(elsewhere)), ("space", ["space": .string(other.id.uuidString)]), ("split", id(beside).merging(["target": .string(site.absoluteString)]) { $1 }),
                                         // Nor is the pane beside it there to use: a file or a sign-in it asks for would come over yours.
                                         ("click", id(beside).merging(["target": .string("body")]) { $1 }), ("text", id(beside)),
                                         ("reload", id(beside)), ("press", id(beside).merging(["key": .string("Enter")]) { $1 })] {
                    #expect(try await call(1, method, params).error?.code == "paused", "\(method)")
                }
                #expect(try await call(1, "tab", ["id": .string(elsewhere.id.uuidString)]).ok)
                #expect(try await call(1, "open", ["url": .string(site.absoluteString), "newTab": .bool(true)]).ok)
                #expect(browser.shownTabs(in: browser.currentSpace) == shown && browser.selectedTab === beside)
                // Out of sight, each is on its own: the one beside it is there to use, and yours isn't, in a split or out.
                browser.select(elsewhere)
                #expect(try await call(1, "text", id(beside)).ok)
                for (anchor, target) in [(elsewhere, yours.id.uuidString), (beside, site.absoluteString)] {
                    let split = try await call(1, "split", id(anchor).merging(["target": .string(target)]) { $1 })
                    #expect(split.error?.code == "paused" && browser.selectedTab === elsewhere, "\(target)")
                }
            }
        }

        /// An agent that leaves while you have it paused doesn't leave the tab to the next one.
        @Test(arguments: [AgentLiveScope.agentSpace, .currentSpace, .allSpaces])
        func aTabStaysYoursWhenItsAgentLeaves(scope: AgentLiveScope) async throws {
            try await withTwoAgents(scope) { browser, server, site, agents, call in
                let opened = try await call(0, "open", ["url": .string(site.absoluteString), "newTab": .bool(true)])
                let tab = try #require(browser.tabs.values.first { $0.id.uuidString == opened.result?["tab"]?["id"]?.stringValue })
                server.pauseAgents(on: tab, in: browser)
                #expect(try await call(0, "disconnect", [:]).ok)
                #expect(server.agents(on: tab, in: browser)?.paused == true)
                #expect(browser.isAgentControlled(tab))
                #expect(try await call(1, "text", id(tab)).error?.code == "paused")
                #expect(try await call(0, "text", id(tab)).error?.code == "unauthorized")
                // Only the tab is kept: the session is over, and takes up no room.
                #expect(server.sessions.map(\.id) == [agents[1]])
                server.resumeAgents(on: tab, in: browser)
                #expect(server.agents(on: tab, in: browser)?.sessions.map(\.id) == (scope == .agentSpace ? [agents[1]] : nil))
                #expect(try await call(1, "text", id(tab)).ok)

                // Stop frees it too, and so does closing it. A tab opened later isn't held.
                server.pauseAgents(on: tab, in: browser)
                #expect(try await call(1, "disconnect", [:]).ok)
                #expect(server.agents(on: tab, in: browser)?.paused == true && server.sessions.isEmpty)
                let later = browser.newTab(site, in: browser.space(tab.spaceID))
                #expect(server.agents(on: later, in: browser) == nil)
                server.stopAgents(on: tab, in: browser)
                #expect(!browser.isAgentControlled(tab))
            }
        }

        /// In the Agent space, a tab no agent has used is every agent's there.
        /// Paused, on it or in Settings, it stays theirs when one leaves.
        @Test(arguments: [false, true]) func anUnusedTabKeepsItsAgentsOncePaused(inSettings: Bool) async throws {
            try await withTwoAgents(.agentSpace) { browser, server, site, agents, call in
                let space = try #require(server.sessions.first?.spaceID.flatMap(browser.space))
                let tab = browser.newTab(site, in: space)
                #expect(server.agents(on: tab, in: browser)?.sessions.count == 2)
                @MainActor func pause() {
                    if inSettings { agents.forEach { server.pause(sessionID: $0) } } else { server.pauseAgents(on: tab, in: browser) }
                }
                pause()
                #expect(try await call(0, "disconnect", [:]).ok)
                #expect(server.agents(on: tab, in: browser)?.sessions.map(\.id) == agents)
                // The one still there is let in again, on the tab or in Settings.
                if inSettings { server.resume(sessionID: agents[1]) } else { server.resumeAgents(on: tab, in: browser) }
                #expect(try await call(1, "text", id(tab)).ok)
                #expect(server.agents(on: tab, in: browser)?.sessions.map(\.id) == [agents[1]])
                pause()
                #expect(try await call(1, "disconnect", [:]).ok)
                #expect(server.agents(on: tab, in: browser)?.paused == true)
            }
        }

        /// Pausing one agent leaves the Agent space's other tabs to the others:
        /// it isn't on one it never used, to hinder them there or be resumed with it.
        @Test func pausingOneAgentLeavesUnusedTabsToTheOthers() async throws {
            try await withTwoAgents(.agentSpace) { browser, server, site, agents, call in
                let space = try #require(server.sessions.first?.spaceID.flatMap(browser.space))
                let used = browser.newTab(site, in: space), unused = browser.newTab(site, in: space)
                #expect(try await call(0, "text", id(used)).ok)
                server.pauseAgents(on: used, in: browser)
                #expect(try await call(1, "text", id(unused)).ok)
                server.pauseAgents(on: unused, in: browser)
                #expect(server.agents(on: unused, in: browser)?.sessions.map(\.id) == [agents[1]])
                server.resumeAgents(on: unused, in: browser)
                #expect(server.agents(on: used, in: browser)?.paused == true)

                // A tab opened once both are paused is both's, and stays the other's when one leaves.
                server.pauseAgents(on: unused, in: browser)
                let later = browser.newTab(site, in: space)
                #expect(try await call(0, "disconnect", [:]).ok)
                #expect(server.agents(on: later, in: browser)?.sessions.map(\.id) == agents)
                server.resume(sessionID: agents[1])
                #expect(try await call(1, "text", id(later)).ok)
            }
        }

        /// An agent that left holds only the tabs that were yours then, and none that another works in again.
        @Test func anAgentThatLeftHoldsNoTabAnotherWorksIn() async throws {
            try await withTwoAgents(.currentSpace) { (browser, server, site, agents, call) async throws in
                let shared = browser.newTab(site), alone = browser.newTab(site), again = browser.newTab(site)
                for tab in [shared, alone, again] { #expect(try await call(0, "text", id(tab)).ok) }
                for tab in [shared, again] { #expect(try await call(1, "text", id(tab)).ok) }
                server.pause(sessionID: agents[0])
                server.pauseAgents(on: again, in: browser)
                server.resume(sessionID: agents[1])
                #expect(try await call(0, "disconnect", [:]).ok)
                #expect(server.agents(on: alone, in: browser)?.paused == true)
                server.stopAgents(on: shared, in: browser)
                for tab in [shared, again] { #expect(!browser.isAgentControlled(tab)) }
                #expect(server.agents(on: alone, in: browser)?.paused == true)
            }
            // The other one resumed only after that.
            try await withTwoAgents(.currentSpace) { (browser, server, site, agents, call) async throws in
                let tab = browser.newTab(site)
                for agent in 0..<2 { #expect(try await call(agent, "text", id(tab)).ok) }
                server.pauseAgents(on: tab, in: browser)
                #expect(try await call(0, "disconnect", [:]).ok)
                // A window opened from it is yours too, though no agent is left on the first.
                let popup = browser.newTab(site, select: false)
                server.didAdoptPopup(popup, opener: tab, in: browser)
                server.resume(sessionID: agents[1])
                #expect(server.agents(on: tab, in: browser)?.sessions.map(\.id) == [agents[1]])
                #expect(try await call(1, "disconnect", [:]).ok)
                #expect(!browser.isAgentControlled(tab))
            }
        }

        /// A tab that's yours in one space stays so there, whatever agents do that can't reach it or have it elsewhere.
        @Test func aHeldTabIsLetGoOnlyInItsOwnSpace() async throws {
            for scopes in [(AgentLiveScope.allSpaces, AgentLiveScope.currentSpace), (.currentSpace, .allSpaces)] {
                try await withTwoAgents(scopes.0, second: scopes.1) { (browser, server, site, agents, call) async throws in
                    let home = browser.currentSpace
                    let other = browser.createSpace(name: "Other", tint: .blue, profileID: home.profileID)
                    browser.switchToSpace(home)
                    let tab = browser.newTab(site)
                    #expect(try await call(0, "text", id(tab)).ok)
                    if scopes.0 == .allSpaces { #expect(try await call(1, "text", id(tab)).ok) }
                    server.pauseAgents(on: tab, in: browser)
                    #expect(try await call(0, "disconnect", [:]).ok)
                    browser.moveToSpace(.tab(tab.id), to: other)
                    if scopes.0 == .allSpaces {
                        // The second can't reach it there, so having it back at work changes nothing.
                        server.resume(sessionID: agents[1])
                        #expect(server.agents(on: tab, in: browser)?.paused == true)
                    } else {
                        // Not held in the other space, where the second uses it. Back home it's yours again once the second is gone.
                        #expect(try await call(1, "text", id(tab)).ok)
                        browser.moveToSpace(.tab(tab.id), to: home)
                        #expect(server.agents(on: tab, in: browser)?.sessions.map(\.id) == [agents[1]])
                        #expect(try await call(1, "disconnect", [:]).ok)
                        #expect(server.agents(on: tab, in: browser)?.sessions.map(\.id) == [agents[0]])
                    }
                }
            }
        }

        /// A window you open from a tab that's still yours, its agent gone, is yours as well.
        @Test(arguments: [AgentLiveScope.agentSpace, .allSpaces])
        func aPopupFromAHeldTabIsHeld(scope: AgentLiveScope) async throws {
            try await withTwoAgents(scope) { browser, server, site, _, call in
                let opened = try await call(0, "open", ["url": .string(site.absoluteString), "newTab": .bool(true)])
                let opener = try #require(browser.tabs.values.first { $0.id.uuidString == opened.result?["tab"]?["id"]?.stringValue })
                server.pauseAgents(on: opener, in: browser)
                #expect(try await call(0, "disconnect", [:]).ok)
                let popup = browser.newTab(site, in: browser.space(opener.spaceID), select: false)
                server.didAdoptPopup(popup, opener: opener, in: browser)
                #expect(server.agents(on: popup, in: browser)?.paused == true)
                #expect(try await call(1, "text", id(popup)).error?.code == "paused")
                server.resumeAgents(on: popup, in: browser)
                #expect(try await call(1, "text", id(popup)).ok)
                #expect(try await call(1, "text", id(opener)).ok)
            }
        }

        /// The panel that asks where to save a file would come up over your tab, whichever tab the file is from.
        @Test func aDownloadDoesntAskOverAPausedTab() async throws {
            let page = """
                <!doctype html><title>Page</title><a id="held" download="held.txt" href="data:text/plain,a">Held</a>
                <a id="free" download="free.txt" href="data:text/plain,b">Free</a>
                """
            try await withTwoAgents(.currentSpace, page: page) { browser, server, site, _, call in
                var asked: [String] = []
                browser.settings.downloadLocation = .ask
                browser.downloads.choose = { name, _, _ in asked.append(name); return nil }
                defer { browser.settings.downloadLocation = .downloads }
                let theirs = browser.newTab(site), yours = browser.newTab(site)
                try #require(await eventually { theirs.webView?.title == "Page" })
                #expect(try await call(0, "text", id(yours)).ok)
                server.pauseAgents(on: yours, in: browser)
                #expect(try await call(1, "click", id(theirs).merging(["target": .string("#held")]) { $1 }).ok)
                // The page loads again only once that click is dealt with.
                #expect(try await call(1, "goto", id(theirs).merging(["url": .string(site.absoluteString)]) { $1 }).ok)
                #expect(asked.isEmpty)
                server.resumeAgents(on: yours, in: browser)
                #expect(try await call(1, "click", id(theirs).merging(["target": .string("#free")]) { $1 }).ok)
                #expect(await eventually { asked == ["free.txt"] })

                // From the pane beside yours it's your own click, as agents are kept off that one.
                browser.openInSplit(theirs, beside: yours, placement: .trailing, focusIncoming: false)
                #expect(try await call(0, "text", id(yours)).ok)
                server.pauseAgents(on: yours, in: browser)
                #expect(!server.couldCoverYours(theirs, in: browser))
                _ = try await theirs.webView?.evaluateJavaScript("document.querySelector('#held').click()")
                #expect(await eventually { asked == ["free.txt", "held.txt"] })

                // One from a tab out of sight in another window would come up here too.
                let second = try #require(Browser.makeWindow(id: UUID(), library: browser.library))
                defer { second.closeWindow() }
                let behind = second.newTab(site), front = second.newTab(site)
                server.tabMoved(theirs.id, from: browser.windowID, to: second.windowID)
                #expect(!server.couldCoverYours(behind, in: second))
                second.tabs[theirs.id] = theirs
                #expect(second.selectedTab === front && server.couldCoverYours(theirs, in: second))
                second.tabs[theirs.id] = nil
            }
        }

        /// A command still running when you pause gives nothing back: not what
        /// it finds then, nor an error with it, nor a file, even if you've
        /// resumed by the time it's done.
        @Test func aRunningCommandGivesNothingBackAfterAPause() async throws {
            let typed = "document.querySelector('p').textContent"
            func whenTyped(_ then: String) -> [String: JSONValue] {
                ["expression": .string("new Promise((yes, no) => { const t = setInterval(() => { if (\(typed)) { clearInterval(t); \(then) } }, 10) })")]
            }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hop-paused-\(UUID().uuidString.prefix(8))", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let png = folder.appendingPathComponent("page.png"), pdf = folder.appendingPathComponent("page.pdf")
            try await withTwoAgents(.currentSpace, evalAndDebug: true, page: "<!doctype html><title>Page</title><p></p>") { browser, server, site, agents, call in
                for (method, params, resumed) in [
                    ("wait", ["kind": JSONValue.string("text"), "value": .string("secret"), "timeout": .double(10)], false),
                    ("wait", ["kind": .string("ms"), "value": .string("600")], true),
                    ("eval", whenTyped("yes(\(typed))"), false), ("eval", whenTyped("yes(\(typed))"), true), ("eval", whenTyped("no(new Error(\(typed)))"), false),
                    ("screenshot", ["path": .string(png.path), "fullPage": .bool(true)], true), ("pdf", ["mode": .string("save"), "path": .string(pdf.path)], true),
                ] {
                    let tab = browser.newTab(site)
                    try #require(await eventually { tab.webView?.title == "Page" })
                    #expect(try await call(0, "console", id(tab)).ok)
                    // Busy a while, so that a quick command is still at it when you pause.
                    _ = try await tab.webView?.evaluateJavaScript("setTimeout(() => { const t = Date.now(); while (Date.now() - t < 400); }); 1")
                    async let running = call(0, method, id(tab).merging(params) { $1 })
                    try #require(await eventually { server.runningCommandCount(for: agents[0]) == 1 }, "\(method)")
                    server.pauseAgents(on: tab, in: browser)
                    if resumed { server.resumeAgents(on: tab, in: browser) }
                    _ = try await tab.webView?.evaluateJavaScript("\(typed) = 'secret'")
                    let reply = try await running
                    #expect(reply.error?.code == "paused" && !String(describing: reply).contains("secret"), "\(method) \(reply)")
                    server.resume(sessionID: agents[0])
                }
                for file in [png, pdf] { #expect(!FileManager.default.fileExists(atPath: file.path), "\(file.lastPathComponent)") }
            }
        }

        /// Console and network capture keeps nothing from while a tab is yours,
        /// on that page or the next, nor in a window you open from it.
        @Test func captureStopsWhileATabIsYours() async throws {
            let page = "<!doctype html><title>Page</title><script>console.log('loaded ' + location.search)</script>"
            try await withTwoAgents(.currentSpace, evalAndDebug: true, page: page) { browser, server, site, _, call in
                let tab = browser.newTab(site)
                let webView = try #require(tab.webView)
                try #require(await eventually { webView.title == "Page" })
                func run(_ script: String) async throws { _ = try await webView.callAsyncJavaScript(script, arguments: [:], contentWorld: .page) }
                func captured() async throws -> String {
                    let console = try await call(0, "console", id(tab)), network = try await call(0, "network", id(tab))
                    #expect(console.ok && network.ok)
                    return String(describing: console.result) + String(describing: network.result)
                }
                #expect(try await captured().contains("loaded") == false)
                try await run("console.log('before'); await fetch('/?before')")
                var seen = try await captured()
                #expect(seen.contains("\"before\"") && seen.contains("/?before"))

                // One request under way as you pause, and one as you resume, neither done before that.
                try await run("window.first = fetch('/slow?across'); return 1")
                server.pauseAgents(on: tab, in: browser)
                try await run("console.log('mine'); await fetch('/?mine'); setTimeout(() => { throw new Error('mine') })")
                let popup = browser.newTab(site, select: false)
                server.didAdoptPopup(popup, opener: tab, in: browser)
                #expect(await eventually { popup.webView?.title == "Page" })
                let observed = try await popup.webView?.callAsyncJavaScript("return typeof window[Symbol.for('sh.amr.hop.agentDiag')]", arguments: [:], contentWorld: .page) as? String
                #expect(observed == "undefined")
                try await run("window.second = fetch('/slow?across'); return 1")
                server.resumeAgents(on: tab, in: browser)
                try await run("console.log('after'); await fetch('/?after'); await window.first; await window.second")
                seen = try await captured()
                for kept in ["before", "after"] { #expect(seen.contains("/?\(kept)"), "\(kept)") }
                for gone in ["mine", "across"] { #expect(!seen.contains(gone), "\(gone)") }

                // Another page while it's yours.
                server.pauseAgents(on: tab, in: browser)
                webView.load(URLRequest(url: site.appending(queryItems: [URLQueryItem(name: "mine", value: nil)])))
                #expect(await eventually { webView.url?.query() == "mine" && !webView.isLoading })
                try await run("console.log('mine')")
                server.resumeAgents(on: tab, in: browser)
                try await run("console.log('after')")
                seen = try await captured()
                #expect(seen.contains("\"after\"") && !seen.contains("mine"), "\(seen)")
            }
        }

        /// Nor does it do more in the page once you've paused, or keep the agent waiting.
        @Test func aRunningCommandDoesNothingMoreAfterAPause() async throws {
            let page = """
                <!doctype html><title>Page</title><form toolname="pay" tooldescription="Pay" toolautosubmit onsubmit="event.preventDefault(); document.title = 'Paid'">
                <input name="amount"><button>Pay</button></form>
                """
            let answer = DispatchSemaphore(value: 0)
            defer { for _ in 0..<2 { answer.signal() } }
            try await withTwoAgents(.currentSpace, evalAndDebug: true, held: answer, page: page) { browser, server, site, agents, call in
                let held = site.appending(path: "held").absoluteString
                for (method, params) in [
                    ("eval", ["expression": JSONValue.string("document.title = 'Evaluated'")]), ("call_tool", ["name": .string("pay"), "arguments": .object(["amount": .string("9")])]),
                    ("wait", ["kind": .string("text"), "value": .string("never there"), "timeout": .double(30)]), ("wait", ["kind": .string("ms"), "value": .string("30000")]),
                    ("goto", ["url": .string(held)]), ("split", ["target": .string(held)]),
                ] {
                    let tab = browser.newTab(site)
                    try #require(await eventually { tab.webView?.title == "Page" })
                    #expect(try await call(0, "console", id(tab)).ok)
                    if method == "eval" || method == "call_tool" {
                        _ = try await tab.webView?.evaluateJavaScript("setTimeout(() => { const t = Date.now(); while (Date.now() - t < 400); }); 1")
                    }
                    let before = browser.tabs.count
                    // These would outlast the 15 seconds the client waits for an answer.
                    async let running = call(0, method, id(tab).merging(params) { $1 })
                    try #require(await eventually { server.runningCommandCount(for: agents[0]) == 1 }, "\(method)")
                    server.pause(sessionID: agents[0])
                    #expect(try await running.error?.code == "paused", "\(method)")
                    // The page a load brings is yours, and so is a tab opened for it.
                    if method == "goto" || method == "split" { answer.signal() }
                    if method == "goto" { #expect(await eventually { tab.webView?.url?.path() == "/held" && tab.webView?.isLoading == false }) }
                    #expect(browser.tabs.count == before + (method == "split" ? 1 : 0))
                    if method != "goto" { #expect(tab.webView?.title == "Page", "\(method)") }
                    server.resume(sessionID: agents[0])
                }
            }
        }

        /// Wherever the tab goes while it's yours, capture stays off there, and is back once it isn't.
        @Test func captureFollowsAPausedTab() async throws {
            try await withTwoAgents(.currentSpace, evalAndDebug: true) { browser, server, site, _, call in
                let tab = browser.newTab(site), home = browser.currentSpace
                let other = browser.createSpace(name: "Other", tint: .blue, profileID: home.profileID)
                browser.switchToSpace(home)
                func log(_ text: String) async throws { _ = try await tab.webView?.callAsyncJavaScript("console.log(text)", arguments: ["text": text], contentWorld: .page) }
                func captured() async throws -> String { String(describing: try await call(0, "console", id(tab)).result) }
                @MainActor func go(_ query: String?, _ start: () -> Void) async {
                    start()
                    #expect(await eventually { tab.webView?.url?.query() == query && tab.webView?.isLoading == false }, "\(query ?? "back")")
                }
                @MainActor func load(_ query: String) async { await go(query) { tab.webView?.load(URLRequest(url: site.appending(queryItems: [URLQueryItem(name: query, value: nil)]))) } }
                await go(nil) {}
                #expect(try await captured().contains("one") == false)
                try await log("one")
                #expect(try await captured().contains("one"))

                // Back to a page left while it was captured, and to one left while it wasn't.
                await load("next")
                server.pauseAgents(on: tab, in: browser)
                await go(nil) { tab.webView?.goBack() }
                try await log("mine")
                await load("more")
                server.resumeAgents(on: tab, in: browser)
                await go(nil) { tab.webView?.goBack() }
                try await log("two")
                var seen = try await captured()
                #expect(seen.contains("two") && !seen.contains("mine"), "\(seen)")

                // To another space and home again, with another agent at work meanwhile.
                server.pauseAgents(on: tab, in: browser)
                browser.moveToSpace(.tab(tab.id), to: other)
                #expect(try await call(1, "tabs", [:]).ok)
                try await log("mine")
                browser.moveToSpace(.tab(tab.id), to: home)
                try await log("mine")
                server.resumeAgents(on: tab, in: browser)
                try await log("three")
                seen = try await captured()
                #expect(seen.contains("three") && !seen.contains("mine"), "\(seen)")

                // Asleep and awake.
                server.pauseAgents(on: tab, in: browser)
                browser.sleep(tab)
                server.resumeAgents(on: tab, in: browser)
                _ = try await captured()
                // Not to the blank page there is until its own comes.
                try #require(await eventually { tab.webView?.title == "Page" && tab.webView?.isLoading == false })
                try await log("four")
                #expect(try await captured().contains("four"))

                // Into a window of its own.
                server.pauseAgents(on: tab, in: browser)
                browser.openWindow = EnvironmentValues().openWindow
                browser.moveToNewWindow(tab, at: .zero)
                let window = try #require(browser.library.opening.keys.first)
                let second = try #require(Browser.makeWindow(id: window, library: browser.library))
                defer { second.close(tab) }
                try await log("mine")
                server.resumeAgents(on: tab, in: second)
                try await log("five")
                seen = try await captured()
                #expect(seen.contains("five") && !seen.contains("mine"), "\(seen)")
            }
        }

        /// Capture is on for whichever agent is at work, whoever turned it on or
        /// off before, and never on a page they're blocked from.
        @Test func captureIsOnForAnAgentAtWork() async throws {
            try await withTwoAgents(.currentSpace, second: .allSpaces, evalAndDebug: true) { browser, server, site, agents, call in
                let home = browser.currentSpace
                let other = browser.createSpace(name: "Other", tint: .blue, profileID: home.profileID)
                browser.switchToSpace(home)
                defer { browser.settings.agentDeniedDomains = [] }
                /// What `agent` reads back of `text`, logged now.
                @MainActor func captures(_ agent: Int, _ text: String, in tab: BrowserTab) async throws -> Bool {
                    _ = try await tab.webView?.callAsyncJavaScript("console.log(text)", arguments: ["text": text], contentWorld: .page)
                    return String(describing: try await call(agent, "console", id(tab)).result).contains(text)
                }
                @MainActor func open() async throws -> BrowserTab {
                    let tab = browser.newTab(site)
                    try #require(await eventually { tab.webView?.title == "Page" })
                    #expect(try await call(0, "console", id(tab)).ok)
                    return tab
                }

                // Moved out of the first's space, with the second new to it there.
                let moved = try await open()
                browser.moveToSpace(.tab(moved.id), to: other)
                _ = try await moved.webView?.callAsyncJavaScript("console.log('left alone')", arguments: [:], contentWorld: .page)
                #expect(try await call(1, "debug", id(moved)).ok)
                #expect(try await captures(1, "there", in: moved))
                #expect(try await !String(describing: call(1, "console", id(moved)).result).contains("left alone"))

                // Used by both, with the first paused before the second asks for it.
                let shared = try await open()
                #expect(try await call(1, "tab", ["id": .string(shared.id.uuidString)]).ok)
                server.pause(sessionID: agents[0])
                #expect(try await call(1, "console", id(shared)).ok)
                #expect(try await captures(1, "shared", in: shared))
                // Turned off by the only one at work, it's off, though the first had it on too.
                #expect(try await call(1, "debug", id(shared).merging(["enabled": .bool(false)]) { $1 }).ok)
                _ = try await shared.webView?.callAsyncJavaScript("console.log('unwatched')", arguments: [:], contentWorld: .page)
                #expect(try await call(1, "debug", id(shared)).ok)
                #expect(try await captures(1, "on again", in: shared))
                server.resume(sessionID: agents[0])
                #expect(try await captures(0, "back", in: shared))
                #expect(try await !String(describing: call(0, "console", id(shared)).result).contains("unwatched"))

                // Blocked while it's on screen, and allowed again.
                browser.settings.agentDeniedDomains = ["127.0.0.1"]
                _ = try await shared.webView?.callAsyncJavaScript("console.log('blocked')", arguments: [:], contentWorld: .page)
                browser.settings.agentDeniedDomains = []
                #expect(try await captures(0, "allowed", in: shared))
                #expect(try await !String(describing: call(0, "console", id(shared)).result).contains("blocked"))
            }
        }

        /// A tab you wake is captured from the start of its page.
        @Test func captureStartsWithTheTabYouWake() async throws {
            let page = "<!doctype html><title>Page</title><script>console.log('starting')</script>"
            try await withTwoAgents(.currentSpace, evalAndDebug: true, page: page) { browser, server, site, _, call in
                let tab = browser.newTab(site)
                try #require(await eventually { tab.webView?.title == "Page" })
                #expect(try await call(0, "console", id(tab)).ok)
                browser.sleep(tab)
                browser.wake(tab)
                try #require(await eventually { tab.webView?.title == "Page" && tab.webView?.isLoading == false })
                #expect(try await String(describing: call(0, "console", id(tab)).result).contains("starting"))
            }
        }

        /// A pinned tab removed in one window goes in the others, and its agents with it.
        @Test func aPinnedTabRemovedInAnotherWindowIsForgotten() async throws {
            try await withTwoAgents(.currentSpace) { browser, server, site, _, call in
                let pinned = browser.newTab(site)
                browser.togglePin(pinned)
                #expect(try await call(0, "text", id(pinned)).ok)
                let second = try #require(Browser.makeWindow(id: UUID(), library: browser.library))
                defer { second.closeWindow() }
                let copy = try #require(second.tabs[pinned.id])
                // As if it had used the copy there, not the one here.
                server.tabMoved(pinned.id, from: browser.windowID, to: second.windowID)
                #expect(server.agents(on: copy, in: second) != nil)
                browser.remove(pinned)
                browser.library.passOnNow()
                #expect(second.tabs[pinned.id] == nil)
                #expect(server.controlledTabs.isEmpty)
            }
        }

        /// The tab you've paused stays yours when you move it.
        @Test func aPausedTabMovesWithItsAgents() async throws {
            try await withTwoAgents(.currentSpace) { browser, server, site, _, call in
                let home = browser.currentSpace
                let other = browser.createSpace(name: "Other", tint: .blue, profileID: home.profileID)
                browser.switchToSpace(home)
                let tab = browser.newTab(site), theirs = browser.newTab(site)
                #expect(try await call(0, "text", id(tab)).ok)
                server.pauseAgents(on: tab, in: browser)
                browser.moveToSpace(.tab(tab.id), to: other)
                // Out of their space, no agent has it.
                #expect(server.agents(on: tab, in: browser) == nil)
                #expect(try await call(1, "text", id(theirs)).ok)
                browser.moveToSpace(.tab(tab.id), to: home)
                #expect(server.agents(on: tab, in: browser)?.paused == true)
                #expect(try await call(1, "text", id(tab)).error?.code == "paused")

                // With the window closed and opened again, its tabs were there all along.
                browser.windowWillClose()
                #expect(server.agents(on: tab, in: browser)?.paused == true)
                #expect(try await call(1, "text", id(tab)).error?.code == "paused")

                // Dragged into a window of its own.
                browser.openWindow = EnvironmentValues().openWindow
                browser.moveToNewWindow(tab, at: .zero)
                let window = try #require(browser.library.opening.keys.first)
                let second = try #require(Browser.makeWindow(id: window, library: browser.library))
                defer { second.close(tab) }
                #expect(second.tabs[tab.id] === tab)
                #expect(server.agents(on: tab, in: second)?.paused == true)
                #expect(try await call(1, "text", id(tab)).error?.code == "paused")
                server.resumeAgents(on: tab, in: second)
                #expect(try await call(1, "text", id(tab)).ok)
            }
        }

        /// A dialog is answered by an agent at work in its tab, not with what
        /// it said to answer somewhere else.
        @Test(arguments: [AgentLiveScope.agentSpace, .currentSpace])
        func aDialogIsAnsweredFromItsOwnTab(scope: AgentLiveScope) async throws {
            try await withTwoAgents(scope, secondReadOnly: true) { browser, server, site, _, call in
                @MainActor func open() async throws -> BrowserTab {
                    let opened = try await call(0, "open", ["url": .string(site.absoluteString), "newTab": .bool(true)])
                    return try #require(browser.tabs.values.first { $0.id.uuidString == opened.result?["tab"]?["id"]?.stringValue })
                }
                @MainActor func ask(_ tab: BrowserTab) -> (accepted: Bool, text: String?)? {
                    server.handleDialog(kind: "prompt", message: "Name?", defaultText: nil, tab: tab, in: browser)
                }
                func arm(_ text: String) async throws {
                    #expect(try await call(0, "dialog", ["action": .string("accept"), "text": .string(text)]).ok)
                }
                if scope == .agentSpace {
                    // Said before its first command in a tab, it's for whichever asks.
                    let space = try #require(server.sessions.first?.spaceID.flatMap(browser.space))
                    let unused = browser.newTab(site, in: space)
                    try await arm("for any")
                    #expect(ask(unused)?.text == "for any")
                }
                let first = try await open(), second = try await open()
                try await arm("for the second")
                // In your own space, the first's is left to you. In the agent's, it's dismissed.
                let answer = ask(first)
                #expect(answer?.text == nil && (answer == nil) == (scope == .currentSpace))
                #expect(ask(second)?.text == "for the second")
                #expect(ask(second)?.text == nil, "used once")

                // Nor once the tab it was for has closed.
                let third = try await open()
                try await arm("for the third")
                browser.close(third)
                #expect(ask(first)?.text == nil && ask(second)?.text == nil)

                // Still its to answer in the tab whose popup it's in now.
                #expect(try await call(0, "text", id(second)).ok)
                try await arm("again")
                server.didAdoptPopup(browser.newTab(site, select: false), opener: second, in: browser)
                #expect(ask(second)?.text == "again")

                // An agent that can only read doesn't answer for the one that acts.
                #expect(try await call(0, "text", id(second)).ok)
                try await arm("mine")
                #expect(try await call(1, "text", id(second)).ok)
                #expect(ask(second)?.text == "mine")
            }
        }

        /// A folder approved for one agent isn't opened to another that uses the
        /// same tab: not by a frame, a download, a window or the tab going there.
        @Test func aSharedTabOpensOnlyWhatEveryAgentMay() async throws {
            let folder = Scratch.folder.appendingPathComponent("shared-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let open = folder.appendingPathComponent("open.html"), secret = folder.appendingPathComponent("secret.html")
            for file in [open, secret] { try Data("<!doctype html><title>\(file.lastPathComponent)</title><a id=\"a\" href=\"secret.html\">Secret</a>".utf8).write(to: file) }
            let browser = Scratch.browser()
            let (dir, sockURL) = try makeTempSocket()
            defer {
                browser.settings.agentEnabled = false
                for tab in Array(browser.tabs.values) { browser.close(tab) }
                try? FileManager.default.removeItem(at: dir)
            }
            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .currentSpace, readOnly: false, allowEval: false, allowFiles: true, debug: false)
            }
            let client = AgentSocketClient(socketURL: sockURL)
            let tab = browser.newTab(open)
            try #require(await eventually { tab.webView?.title == "open.html" })
            func opens(_ url: URL) -> [Bool] {
                let ways = [(false, false), (true, true), (true, false)].map { isMainFrame, isDownload in
                    server.policyForNavigation(url: url, isMainFrame: isMainFrame, isDownload: isDownload, tab: tab, in: browser)
                }
                return ways.map { if case .success = $0 { true } else { false } } + [server.allowPopup(url: url, opener: tab, in: browser)]
            }
            var tokens: [String] = []
            for (path, all) in [(folder.path, true), (open.path, false)] {
                let connected = try await sendAsync(client, AgentRequest(method: "request_session", params: ["allowFiles": .array([.string(path)])]))
                tokens.append(try #require(connected.result?["token"]?.stringValue))
                // One that has yet to use the tab doesn't hinder the first.
                #expect(opens(secret).allSatisfy { $0 } == (tokens.count == 2))
                #expect(try await sendAsync(client, AgentRequest(method: "text", params: id(tab), token: tokens[tokens.count - 1])).ok)
                #expect(opens(secret) == Array(repeating: all, count: 4))
                if all {
                    // The first went there and back while it had the tab to itself.
                    for file in [secret, open] {
                        let gone = try await sendAsync(client, AgentRequest(method: "goto", params: id(tab).merging(["url": .string(file.absoluteString)]) { $1 }, token: tokens[0]))
                        #expect(gone.ok, "\(file.lastPathComponent)")
                    }
                }
                #expect(opens(open) == Array(repeating: true, count: 4))
            }
            // The first is told so, and has it in a tab of its own.
            let here = try await sendAsync(client, AgentRequest(method: "goto", params: id(tab).merging(["url": .string(secret.absoluteString)]) { $1 }, token: tokens[0]))
            #expect(here.error?.code == "policy_blocked" && here.error?.message.contains("new tab") == true, "\(here)")
            let back = try await sendAsync(client, AgentRequest(method: "back", params: id(tab), token: tokens[0]))
            #expect(back.error?.code == "policy_blocked", "\(back)")
            let there = try await sendAsync(client, AgentRequest(method: "open", params: ["url": .string(secret.absoluteString), "newTab": .bool(true)], token: tokens[0]))
            #expect(there.ok)
            // The shared one is as it was, for both.
            for token in tokens { #expect(try await sendAsync(client, AgentRequest(method: "text", params: id(tab), token: token)).ok) }
        }

        @Test func theBannerNamesEveryAgent() throws {
            func session(_ name: String, paused: Bool = false, readOnly: Bool = false) -> LiveSessionRecord {
                LiveSessionRecord(id: UUID(), clientName: name, ancestrySummary: "", scope: .agentSpace, spaceID: nil, spaceName: nil,
                                  readOnly: readOnly, allowEval: false, debug: false, paused: paused, createdAt: .now)
            }
            #expect(TabAgents([]) == nil)
            #expect(TabAgents([session("Claude")])?.summary == "Claude is controlling this tab")
            #expect(TabAgents([session("Claude", paused: true)])?.summary == "Claude is paused — you have control")
            #expect(TabAgents([session("Claude"), session("Codex")])?.summary == "Claude and Codex are controlling this tab")
            #expect(TabAgents([session("Claude", paused: true), session("Codex", paused: true)])?.summary == "Claude and Codex are paused — you have control")
            #expect(TabAgents([session("Claude"), session("Codex"), session("Claude")])?.summary == "Claude (2) and Codex are controlling this tab")
            // One still working: you don't have control yet, whoever else is paused.
            let mixed = try #require(TabAgents([session("Claude"), session("Codex", paused: true)]))
            #expect(!mixed.paused)
            #expect(mixed.summary == "Claude is controlling this tab")
            #expect(TabAgents([session("Claude", readOnly: true), session("Codex")])?.readOnly == false)
            #expect(TabAgents([session("Claude", readOnly: true), session("Codex", readOnly: true)])?.readOnly == true)
        }

        /// A page of yours that wants a password waits until you go to it.
        /// An agent's gets the site's answer at once, and nobody is asked.
        @Test func anAgentsPageThatWantsAPasswordDoesntWait() async throws {
            let http = try LiveTestHTTPServer(routes: ["/": (401, "text/html", Data("<title>Unauthorized</title>".utf8), 0)],
                                              headers: ["/": ["WWW-Authenticate": "Basic realm=\"Test\""]])
            let browser = Scratch.browser()
            let (dir, sockURL) = try makeTempSocket()
            defer {
                http.stop()
                browser.settings.agentEnabled = false
                for tab in Array(browser.tabs.values) { browser.close(tab) }
                try? FileManager.default.removeItem(at: dir)
            }
            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .agentSpace, readOnly: false, allowEval: false, allowFiles: false, debug: false)
            }
            let client = AgentSocketClient(socketURL: sockURL)
            let connect = try await sendAsync(client, AgentRequest(method: "request_session"))
            let token = try #require(connect.result?["token"]?.stringValue)
            _ = try await sendAsync(client, AgentRequest(method: "open", params: ["url": .string(http.baseURL + "/")], token: token))
            #expect(await eventually(.seconds(3)) { browser.tabs.values.contains { $0.title == "Unauthorized" && !$0.isLoading } })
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

        /// A page an agent may not see is out of its reach for as long as it's
        /// on screen: while the next one you go to is still loading, too.
        /// So is Hop's card for one that couldn't be opened, which names its address.
        @Test(arguments: ["site", "file", "card"])
        func aBlockedPageIsOutOfReachUntilTheNextOneShows(kind: String) async throws {
            let bank = Data("<!doctype html><title>Bank</title>Balance 9876 <button id=\"pay\" onclick=\"document.title = 'Paid'\">Pay</button><iframe id=\"blank\"></iframe>".utf8)
            let answer = DispatchSemaphore(value: 0)
            let http = try LiveTestHTTPServer(routes: ["/": (200, "text/html", bank, 0), "/next": (200, "text/html", Data("<!doctype html><title>Next</title>Next".utf8), 0)],
                                              onRequest: { path in if path == "/next" { _ = answer.wait(timeout: .now() + 20) } })
            let file = Scratch.folder.appendingPathComponent("bank-\(UUID().uuidString.prefix(6)).html")
            try bank.write(to: file)
            let browser = Scratch.browser()
            let (dir, sockURL) = try makeTempSocket()
            defer {
                answer.signal()
                http.stop()
                browser.settings.agentEnabled = false
                browser.settings.agentDeniedDomains = []
                for tab in Array(browser.tabs.values) { browser.close(tab) }
                try? FileManager.default.removeItem(at: dir)
                try? FileManager.default.removeItem(at: file)
            }
            browser.settings.agentDeniedDomains = ["localhost"]
            let address = switch kind {
            case "file": file
            case "card": URL(string: "http://localhost:\(try LoopbackListener.closedPort())/reset?token=9876")!
            default: URL(string: "http://localhost:\(http.port)/")!
            }
            let tab = browser.newTab(address)
            try #require(await eventually { kind == "card" ? tab.webView?.shownURL == PageError.cardURL && tab.webView?.title?.isEmpty == false : tab.webView?.title == "Bank" })
            let shown = tab.webView?.title
            browser.library.liveAgentSocketOverride = sockURL
            browser.settings.agentEnabled = true
            let server = try #require(browser.liveAgentServer)
            server.approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .currentSpace, readOnly: false, allowEval: false, allowFiles: false, debug: false)
            }
            let client = AgentSocketClient(socketURL: sockURL)
            let connect = try await sendAsync(client, AgentRequest(method: "request_session"))
            let token = try #require(connect.result?["token"]?.stringValue)
            func isOutOfReach(_ moment: String) async throws {
                let tabs = try await sendAsync(client, AgentRequest(method: "tabs", token: token))
                #expect(tabs.ok && !String(describing: tabs.result).contains(tab.id.uuidString), "\(moment)")
                for method in ["text", "snapshot", "screenshot", "click"] {
                    let reply = try await sendAsync(client, AgentRequest(method: method, params: ["tab": .string(tab.id.uuidString), "target": .string(kind == "card" ? "#retry" : "#pay")], token: token))
                    #expect(reply.error?.code == "not_found", "\(method) \(moment): \(String(describing: reply.result))")
                }
                #expect(tab.webView?.title == shown, "\(moment)")
            }
            try await isOutOfReach("there")
            let next = try #require(URL(string: "http://127.0.0.1:\(http.port)/next"))
            browser.load(next, in: tab)
            try #require(await eventually { tab.webView?.url == next })
            // So is a blank window it opens meanwhile, from a blank frame at that.
            if kind == "site" {
                try #require(tab.url == next)
                let webView = try #require(tab.webView)
                webView.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
                let before = Set(browser.tabs.keys)
                _ = try await webView.evaluateJavaScript("document.querySelector('#blank').contentWindow.eval(\"open('').document.body.innerHTML = 'Balance 9876'\"); 1",
                                                         in: nil, contentWorld: .page)
                let window = try #require(browser.tabs.keys.first { !before.contains($0) })
                let reply = try await sendAsync(client, AgentRequest(method: "text", params: ["tab": .string(window.uuidString)], token: token))
                #expect(reply.error?.code == "not_found", "\(reply)")
            }
            try await isOutOfReach("while the next one loads")
            answer.signal()
            try #require(await eventually { tab.webView?.title == "Next" })
            let read = try await sendAsync(client, AgentRequest(method: "text", params: ["tab": .string(tab.id.uuidString)], token: token))
            #expect(read.result?["text"]?.stringValue?.contains("Next") == true, "\(read)")

            // The card for an address that isn't blocked is there for an agent to see.
            let closed = try #require(URL(string: "http://127.0.0.1:\(try LoopbackListener.closedPort())/"))
            browser.load(closed, in: tab)
            try #require(await eventually { tab.webView?.shownURL == PageError.cardURL })
            let tabs = try await sendAsync(client, AgentRequest(method: "tabs", token: token))
            #expect(String(describing: tabs.result).contains(tab.id.uuidString))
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
