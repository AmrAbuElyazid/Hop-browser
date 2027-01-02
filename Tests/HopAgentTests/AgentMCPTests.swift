import Darwin
import Foundation
import Testing
@testable import HopAgent

@Suite("AgentMCP Server")
nonisolated struct AgentMCPTests {
    private nonisolated final class RecordedCalls: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(AgentRequest, Bool, TimeInterval)] = []

        func append(_ item: (AgentRequest, Bool, TimeInterval)) {
            lock.withLock { items.append(item) }
        }

        var snapshot: [(AgentRequest, Bool, TimeInterval)] {
            lock.withLock { items }
        }
    }

    @Test func initializePingToolsListBatchesAndJsonRpcErrors() throws {
        let recorded = RecordedCalls()
        let server = AgentMCPServer(modeDescription: "headless", defaultTimeoutSeconds: 35.0) { req, autoStart, timeout, _ in
            recorded.append((req, autoStart, timeout))
            if req.method == "open" {
                return .success(id: req.id, result: .object([
                    "tab": .object(["id": .string("tab-1"), "url": .string("https://example.com"), "title": .string("Example")]),
                ]))
            }
            if req.method == "snapshot" {
                return .success(id: req.id, result: .object([
                    "url": .string("https://example.com"),
                    "title": .string("Example"),
                    "tree": .string("- button \"Go\" [ref=@e1]"),
                    "refsCount": .int(1),
                    "truncated": .bool(false),
                ]))
            }
            if req.method == "wait" {
                return .success(id: req.id, result: .object(["waited": .bool(true)]))
            }
            if req.method == "tab" || req.method == "show" || req.method == "hover" || req.method == "check"
                || req.method == "dialog" || req.method == "upload" || req.method == "cookies" || req.method == "debug" {
                return .success(id: req.id, result: .object(["ok": .bool(true), "method": .string(req.method)]))
            }
            if req.method == "pdf" {
                return .success(id: req.id, result: .object(["pageCount": .int(2), "text": .string("PDF body text")]))
            }
            return .failure(id: req.id, error: .staleRef("Ref @e99 was not found in the current document; run 'hop snapshot' to refresh."))
        }

        // 1. Parse error -> -32700
        let parseErr = try #require(server.handleMessageData(Data("{bad json".utf8)))
        #expect(parseErr["error"]?["code"]?.intValue == -32700)

        // 2. Invalid jsonrpc version -> -32600; invalid object without `id` -> -32600 with id: null
        let invalidVer = try #require(server.handleMessageData(Data(#"{"jsonrpc":"1.0","id":1,"method":"ping"}"#.utf8)))
        #expect(invalidVer["error"]?["code"]?.intValue == -32600)

        let invalidNoID = try #require(server.handleMessageData(Data(#"{"foo":1}"#.utf8)))
        #expect(invalidNoID["error"]?["code"]?.intValue == -32600)
        #expect(invalidNoID["id"] == .null)

        // 3. Invalid `id` types (null, bool, array, object) -> -32600
        for badIDJSON in [
            #"{"jsonrpc":"2.0","id":null,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":true,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":[1],"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":{"a":1},"method":"ping"}"#,
        ] {
            let err = try #require(server.handleMessageData(Data(badIDJSON.utf8)))
            #expect(err["error"]?["code"]?.intValue == -32600)
            #expect(err["id"] == .null)
        }

        // 4. Non-object `params` -> -32602
        let badParams = try #require(server.handleMessageData(Data(#"{"jsonrpc":"2.0","id":10,"method":"ping","params":[1,2]}"#.utf8)))
        #expect(badParams["error"]?["code"]?.intValue == -32602)
        #expect(badParams["id"]?.intValue == 10)

        // 5. JSON-RPC 2.0 batches (empty -> -32600; mixed requests + notification -> array of request responses; notification-only -> nil)
        let emptyBatch = try #require(server.handleMessageData(Data("[]".utf8)))
        #expect(emptyBatch["error"]?["code"]?.intValue == -32600)

        let batchResp = try #require(server.handleMessageData(Data(#"[{"jsonrpc":"2.0","id":"b1","method":"ping"},{"jsonrpc":"2.0","method":"notifications/initialized"},{"jsonrpc":"2.0","id":"b2","method":"ping"}]"#.utf8)))
        let batchItems = try #require(batchResp.arrayValue)
        #expect(batchItems.count == 2)
        #expect(batchItems[0]["id"]?.stringValue == "b1")
        #expect(batchItems[1]["id"]?.stringValue == "b2")

        let notifOnlyBatch = server.handleMessageData(Data(#"[{"jsonrpc":"2.0","method":"notifications/initialized"}]"#.utf8))
        #expect(notifOnlyBatch == nil)

        // 6. Initialize negotiates supported protocolVersion
        let initResp = try #require(server.handleMessageData(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}"#.utf8)))
        #expect(initResp["id"]?.intValue == 1)
        #expect(initResp["result"]?["protocolVersion"]?.stringValue == "2024-11-05")
        #expect(initResp["result"]?["serverInfo"]?["name"]?.stringValue == "hop")

        // 7. Notification (no `id`) MUST return nil
        let notif = server.handleMessageData(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        #expect(notif == nil)

        // 8. Ping returns empty object
        let ping = try #require(server.handleMessageData(Data(#"{"jsonrpc":"2.0","id":"p1","method":"ping"}"#.utf8)))
        #expect(ping["id"]?.stringValue == "p1")
        #expect(ping["result"] == .object([:]))

        // 9. tools/list returns all 24 tools; browser_screenshot & browser_pdf are strictly read-only (no filesystem write paths)
        let listResp = try #require(server.handleMessageData(Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#.utf8)))
        let tools = try #require(listResp["result"]?["tools"]?.arrayValue)
        #expect(tools.count == 24)
        let shotTool = try #require(tools.first { $0["name"]?.stringValue == "browser_screenshot" })
        #expect(shotTool["annotations"]?["readOnlyHint"]?.boolValue == true)
        #expect(shotTool["inputSchema"]?["properties"]?["path"] == nil)
        #expect(shotTool["inputSchema"]?["properties"]?["retina"] != nil)
        let pdfTool = try #require(tools.first { $0["name"]?.stringValue == "browser_pdf" })
        #expect(pdfTool["annotations"]?["readOnlyHint"]?.boolValue == true)
        #expect(pdfTool["inputSchema"]?["properties"]?["path"] == nil)

        // 10. tools/call routes cleanly, extends socket timeout for long browser_wait, and avoids redundant tab/id params
        let openCall = try #require(server.handleMessageData(Data(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"browser_open","arguments":{"url":"https://example.com"}}}"#.utf8)))
        #expect(openCall["result"]?["isError"]?.boolValue == false)

        let snapCall = try #require(server.handleMessageData(Data(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"browser_snapshot","arguments":{"interactiveOnly":true}}}"#.utf8)))
        #expect(snapCall["result"]?["isError"]?.boolValue == false)
        let snapText = snapCall["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        #expect(snapText.contains("# Example — https://example.com"))
        #expect(snapText.contains("[ref=@e1]"))

        let waitCall = try #require(server.handleMessageData(Data(#"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"browser_wait","arguments":{"kind":"selector","value":"main","timeout":55}}}"#.utf8)))
        #expect(waitCall["result"]?["isError"]?.boolValue == false)

        let tabSelect = try #require(server.handleMessageData(Data(#"{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"browser_tabs","arguments":{"action":"select","tab":"tab-9"}}}"#.utf8)))
        #expect(tabSelect["result"]?["isError"]?.boolValue == false)

        let calls = recorded.snapshot
        #expect(calls.count == 4)
        #expect(calls[0].0.method == "open" && calls[0].1 == true)
        #expect(calls[2].0.method == "wait" && calls[2].2 >= 60.0)
        #expect(calls[3].0.method == "tab")
        #expect(calls[3].0.params?["id"]?.stringValue == "tab-9")
        #expect(calls[3].0.params?["tab"] == nil)

        // 11. Backend errors become MCP isError: true tool results with MCP-adapted tool hints (no CLI 'hop snapshot' leakage)
        let errCall = try #require(server.handleMessageData(Data(#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"browser_click","arguments":{"target":"@e99"}}}"#.utf8)))
        #expect(errCall["result"]?["isError"]?.boolValue == true)
        let errText = errCall["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        #expect(errText.contains("[stale_ref]"))
        #expect(errText.contains("browser_snapshot"))
        #expect(!errText.contains("hop snapshot"))

        // 11b. Newly added MCP tools route cleanly and enforce validation (e.g. pdf refuses 'save').
        let hoverCall = try #require(server.handleMessageData(Data(#"{"jsonrpc":"2.0","id":20,"method":"tools/call","params":{"name":"browser_hover","arguments":{"target":"@e1"}}}"#.utf8)))
        #expect(hoverCall["result"]?["isError"]?.boolValue == false)
        let checkCall = try #require(server.handleMessageData(Data(##"{"jsonrpc":"2.0","id":21,"method":"tools/call","params":{"name":"browser_check","arguments":{"target":"#cb","checked":false}}}"##.utf8)))
        #expect(checkCall["result"]?["isError"]?.boolValue == false)
        let dialogCall = try #require(server.handleMessageData(Data(#"{"jsonrpc":"2.0","id":22,"method":"tools/call","params":{"name":"browser_dialog","arguments":{"action":"accept","text":"ok"}}}"#.utf8)))
        #expect(dialogCall["result"]?["isError"]?.boolValue == false)
        let dialogClear = try #require(server.handleMessageData(Data(#"{"jsonrpc":"2.0","id":23,"method":"tools/call","params":{"name":"browser_dialog","arguments":{"action":"clear"}}}"#.utf8)))
        #expect(dialogClear["result"]?["isError"]?.boolValue == false)
        let pdfCall = try #require(server.handleMessageData(Data(#"{"jsonrpc":"2.0","id":24,"method":"tools/call","params":{"name":"browser_pdf","arguments":{"mode":"text"}}}"#.utf8)))
        #expect(pdfCall["result"]?["isError"]?.boolValue == false)
        #expect(pdfCall["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue == "PDF body text")
        let pdfSaveBlocked = try #require(server.handleMessageData(Data(#"{"jsonrpc":"2.0","id":25,"method":"tools/call","params":{"name":"browser_pdf","arguments":{"mode":"save"}}}"#.utf8)))
        #expect(pdfSaveBlocked["result"]?["isError"]?.boolValue == true)
        let cookiesCall = try #require(server.handleMessageData(Data(#"{"jsonrpc":"2.0","id":26,"method":"tools/call","params":{"name":"browser_cookies","arguments":{"action":"list"}}}"#.utf8)))
        #expect(cookiesCall["result"]?["isError"]?.boolValue == false)
        let debugCall = try #require(server.handleMessageData(Data(#"{"jsonrpc":"2.0","id":27,"method":"tools/call","params":{"name":"browser_debug","arguments":{"action":"status"}}}"#.utf8)))
        #expect(debugCall["result"]?["isError"]?.boolValue == false)
        let showCall = try #require(server.handleMessageData(Data(#"{"jsonrpc":"2.0","id":28,"method":"tools/call","params":{"name":"browser_tabs","arguments":{"action":"show"}}}"#.utf8)))
        #expect(showCall["result"]?["isError"]?.boolValue == false)
        let uploadCall = try #require(server.handleMessageData(Data(##"{"jsonrpc":"2.0","id":29,"method":"tools/call","params":{"name":"browser_upload","arguments":{"target":"#file","path":"/tmp/sample.txt"}}}"##.utf8)))
        #expect(uploadCall["result"]?["isError"]?.boolValue == false)

        // 11c. The server's --timeout reaches the calls that run a page's own code.
        for (id, call) in [(30, #""name":"browser_eval","arguments":{"expression":"1"}"#),
                           (31, #""name":"browser_page_tools","arguments":{"action":"call","name":"slow"}"#)] {
            _ = server.handleMessageData(Data(#"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{\#(call)}}"#.utf8))
            #expect(recorded.snapshot.last?.0.params?["timeout"]?.doubleValue == 33)
        }

        // 12. Unknown tool -> -32602; unknown method -> -32601
        let badTool = try #require(server.handleMessageData(Data(#"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"nope","arguments":{}}}"#.utf8)))
        #expect(badTool["error"]?["code"]?.intValue == -32602)

        let badMethod = try #require(server.handleMessageData(Data(#"{"jsonrpc":"2.0","id":7,"method":"resources/list"}"#.utf8)))
        #expect(badMethod["error"]?["code"]?.intValue == -32601)
    }

    @Test func stdioPipeRoundTripInlineScreenshotAndNonBlockingPingDuringSlowTool() throws {
        let tmpPNG = FileManager.default.temporaryDirectory
            .appendingPathComponent("hop-mcp-test-\(UUID().uuidString.prefix(8)).png")
        let fakePNGBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00])
        try fakePNGBytes.write(to: tmpPNG)
        defer { try? FileManager.default.removeItem(at: tmpPNG) }

        let gate = DispatchSemaphore(value: 0)
        let toolEntered = DispatchSemaphore(value: 0)

        let server = AgentMCPServer(modeDescription: "headless") { req, _, _, _ in
            if req.method == "wait" {
                toolEntered.signal()
                _ = gate.wait(timeout: .now() + .seconds(5))
                return .success(id: req.id, result: .object(["waited": .bool(true)]))
            }
            if req.method == "screenshot" {
                return .success(id: req.id, result: .object([
                    "path": .string(tmpPNG.path),
                    "bytes": .int(fakePNGBytes.count),
                    "width": .int(640),
                    "height": .int(480),
                ]))
            }
            return .success(id: req.id, result: .object(["ok": .bool(true)]))
        }

        var inFDs: [Int32] = [0, 0]
        var outFDs: [Int32] = [0, 0]
        #expect(Darwin.pipe(&inFDs) == 0)
        #expect(Darwin.pipe(&outFDs) == 0)
        _ = fcntl(inFDs[1], F_SETNOSIGPIPE, 1)
        _ = fcntl(outFDs[1], F_SETNOSIGPIPE, 1)

        // Make stdin non-blocking to verify EAGAIN handling never exits the loop prematurely.
        let flags = fcntl(inFDs[0], F_GETFL)
        #expect(fcntl(inFDs[0], F_SETFL, flags | O_NONBLOCK) == 0)

        let serverDone = DispatchSemaphore(value: 0)
        var inWriteClosed = false
        var serverFinished = false
        defer {
            gate.signal()
            if !inWriteClosed {
                Darwin.close(inFDs[1])
                inWriteClosed = true
            }
            if !serverFinished {
                _ = serverDone.wait(timeout: .now() + .seconds(5))
            }
            Darwin.close(inFDs[0])
            Darwin.close(outFDs[0])
        }

        DispatchQueue.global(qos: .userInitiated).async {
            server.runStdio(inputFD: inFDs[0], outputFD: outFDs[1])
            Darwin.close(outFDs[1])
            serverDone.signal()
        }

        func sendLine(_ s: String) throws {
            try Self.writeAll(Data((s + "\n").utf8), to: inFDs[1])
        }

        // 1. Initialize + notification + screenshot
        try sendLine(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#)
        try sendLine(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        try sendLine(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"browser_screenshot","arguments":{}}}"#)

        let resp1 = try Self.readJSONLine(from: outFDs[0])
        #expect(resp1["id"]?.intValue == 1)
        #expect(resp1["result"]?["protocolVersion"]?.stringValue == "2025-03-26")

        let resp2 = try Self.readJSONLine(from: outFDs[0])
        #expect(resp2["id"]?.intValue == 2)
        let blocks = try #require(resp2["result"]?["content"]?.arrayValue)
        #expect(blocks.count == 2)
        #expect(blocks[1]["type"]?.stringValue == "image")
        #expect(blocks[1]["data"]?.stringValue == fakePNGBytes.base64EncodedString())
        #expect(!FileManager.default.fileExists(atPath: tmpPNG.path))

        // 2. While a slow tool call (or live approval wait) blocks the worker queue, `ping` still answers immediately!
        try sendLine(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"browser_wait","arguments":{"kind":"ms","value":"100"}}}"#)
        #expect(toolEntered.wait(timeout: .now() + .seconds(3)) == .success)

        try sendLine(#"{"jsonrpc":"2.0","id":4,"method":"ping"}"#)
        let pingResp = try Self.readJSONLine(from: outFDs[0])
        #expect(pingResp["id"]?.intValue == 4)
        #expect(pingResp["result"] == .object([:]))

        // Release slow tool and close stdin cleanly.
        gate.signal()
        let slowResp = try Self.readJSONLine(from: outFDs[0])
        #expect(slowResp["id"]?.intValue == 3)
        #expect(slowResp["result"]?["isError"]?.boolValue == false)

        Darwin.close(inFDs[1])
        inWriteClosed = true
        serverFinished = serverDone.wait(timeout: .now() + .seconds(3)) == .success
        #expect(serverFinished)
    }

    @Test func aCancelledCallStopsAndTheNextOneRuns() throws {
        let running = DispatchSemaphore(value: 0)
        let ran = RecordedCalls()
        let server = AgentMCPServer { req, autoStart, timeout, cancellation in
            ran.append((req, autoStart, timeout))
            if req.method == "wait" {
                running.signal()
                let deadline = ContinuousClock.now + .seconds(10)
                while !cancellation.isCancelled, ContinuousClock.now < deadline { usleep(5_000) }
            }
            return .success(id: req.id, result: .object(["ok": .bool(true)]))
        }
        var inFDs: [Int32] = [0, 0], outFDs: [Int32] = [0, 0]
        #expect(Darwin.pipe(&inFDs) == 0)
        #expect(Darwin.pipe(&outFDs) == 0)
        _ = fcntl(outFDs[1], F_SETNOSIGPIPE, 1)
        let done = DispatchSemaphore(value: 0)
        let (input, output) = (inFDs[0], outFDs[1])
        DispatchQueue.global(qos: .userInitiated).async {
            server.runStdio(inputFD: input, outputFD: output)
            done.signal()
        }
        defer {
            Darwin.close(inFDs[1])
            #expect(done.wait(timeout: .now() + .seconds(12)) == .success)
            for fd in [inFDs[0], outFDs[0], outFDs[1]] { Darwin.close(fd) }
        }
        func send(_ line: String) throws { try Self.writeAll(Data((line + "\n").utf8), to: inFDs[1]) }

        try send(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"browser_wait","arguments":{"kind":"load"}}}"#)
        #expect(running.wait(timeout: .now() + .seconds(5)) == .success)
        // One waiting its turn, then one that stays.
        try send(##"{"jsonrpc":"2.0","id":"two","method":"tools/call","params":{"name":"browser_click","arguments":{"target":"#buy"}}}"##)
        // The cancellation may share its line with another call.
        try send(#"[{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"two"}},{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"browser_tabs","arguments":{}}}]"#)
        try send(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#)

        // Neither cancelled call answers, and the click never happened.
        #expect(try Self.readJSONLine(from: outFDs[0]).arrayValue?.map { $0["id"]?.intValue } == [3])
        #expect(ran.snapshot.map(\.0.method) == ["wait", "tabs"])
    }

    @Test func oversizeLineRecoveryAndStopFDImmediateShutdown() throws {
        let server = AgentMCPServer(modeDescription: "headless") { req, _, _, _ in
            .success(id: req.id, result: .object(["ok": .bool(true)]))
        }

        // Part A: >16 MB line triggers -32600 and recovers cleanly for the following valid request.
        var inFDs: [Int32] = [0, 0]
        var outFDs: [Int32] = [0, 0]
        var stopFDs: [Int32] = [0, 0]
        #expect(Darwin.pipe(&inFDs) == 0)
        #expect(Darwin.pipe(&outFDs) == 0)
        #expect(Darwin.pipe(&stopFDs) == 0)
        _ = fcntl(inFDs[1], F_SETNOSIGPIPE, 1)
        _ = fcntl(outFDs[1], F_SETNOSIGPIPE, 1)
        _ = fcntl(stopFDs[1], F_SETNOSIGPIPE, 1)

        let done = DispatchSemaphore(value: 0)
        let writerDone = DispatchSemaphore(value: 0)
        var inWriteClosed = false
        var serverFinished = false
        var writerFinished = false
        defer {
            if !serverFinished {
                var wake: UInt8 = 1
                _ = Darwin.write(stopFDs[1], &wake, 1)
                _ = done.wait(timeout: .now() + .seconds(5))
            }
            // Close the read end first so a writer still blocked on a full pipe immediately
            // receives EPIPE (SIGPIPE is disabled) before we wait on writerDone and close inFDs[1].
            Darwin.close(inFDs[0])
            if !writerFinished {
                _ = writerDone.wait(timeout: .now() + .seconds(5))
            }
            if !inWriteClosed {
                Darwin.close(inFDs[1])
                inWriteClosed = true
            }
            Darwin.close(outFDs[0])
            Darwin.close(stopFDs[0])
            Darwin.close(stopFDs[1])
        }

        DispatchQueue.global(qos: .userInitiated).async {
            server.runStdio(inputFD: inFDs[0], outputFD: outFDs[1], stopFD: stopFDs[0])
            Darwin.close(outFDs[1])
            done.signal()
        }

        // Write 16 MiB + 128 bytes of garbage followed by newline + valid ping on a writer thread
        // (pipe capacity is smaller than 16 MiB so writer must run concurrently with reader).
        let inWriteFD = inFDs[1]
        DispatchQueue.global(qos: .userInitiated).async {
            let chunk = Data(repeating: 0x61, count: 65_536) // 'a'
            let chunksNeeded = (AgentMCPServer.maxInputLineBytes / chunk.count) + 1
            for _ in 0..<chunksNeeded {
                if (try? Self.writeAll(chunk, to: inWriteFD)) == nil { break }
            }
            let tail = Data("\n{\"jsonrpc\":\"2.0\",\"id\":\"after-big\",\"method\":\"ping\"}\n".utf8)
            _ = try? Self.writeAll(tail, to: inWriteFD)
            writerDone.signal()
        }

        let errResp = try Self.readJSONLine(from: outFDs[0], timeoutSeconds: 10)
        #expect(errResp["error"]?["code"]?.intValue == -32600)

        let pingResp = try Self.readJSONLine(from: outFDs[0], timeoutSeconds: 10)
        #expect(pingResp["id"]?.stringValue == "after-big")
        #expect(pingResp["result"] == .object([:]))
        writerFinished = writerDone.wait(timeout: .now() + .seconds(5)) == .success
        #expect(writerFinished)

        // Part B: While stdin is STILL OPEN (no EOF), waking `stopFD` terminates runStdio immediately.
        var wake: UInt8 = 1
        _ = Darwin.write(stopFDs[1], &wake, 1)
        serverFinished = done.wait(timeout: .now() + .seconds(2)) == .success
        #expect(serverFinished)
        Darwin.close(inFDs[1])
        inWriteClosed = true
    }

    private static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if n > 0 {
                    sent += n
                } else if errno == EINTR {
                    continue
                } else {
                    throw AgentError.internalError("Pipe write failed (errno \(errno))")
                }
            }
        }
    }

    private static func readJSONLine(from fd: Int32, timeoutSeconds: TimeInterval = 5.0) throws -> JSONValue {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var buf: [UInt8] = []
        var b: UInt8 = 0
        while true {
            let remainingMs = Int32(max(0, ceil(deadline.timeIntervalSinceNow * 1000)))
            if remainingMs == 0 {
                throw AgentError.timeout("Timed out waiting for MCP stdio response line")
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, remainingMs)
            if ready < 0 {
                if errno == EINTR { continue }
                throw AgentError.internalError("poll failed (errno \(errno))")
            }
            if ready == 0 {
                throw AgentError.timeout("Timed out waiting for MCP stdio response line")
            }
            let n = Darwin.read(fd, &b, 1)
            if n < 0 {
                if errno == EINTR { continue }
                throw AgentError.internalError("read failed (errno \(errno))")
            }
            if n == 0 || b == 0x0A { break }
            buf.append(b)
        }
        return try JSONDecoder().decode(JSONValue.self, from: Data(buf))
    }
}
