import Darwin
import Foundation

/// Pure Swift stdio JSON-RPC 2.0 Model Context Protocol (MCP) server for Hop.
///
/// Transport: newline-delimited JSON-RPC 2.0 over stdin/stdout (MCP 2024-11-05 & 2025-03-26).
/// Zero external dependencies; never writes diagnostics to stdout.
public nonisolated final class AgentMCPServer: @unchecked Sendable {
    public typealias Backend = @Sendable (_ request: AgentRequest, _ autoStart: Bool, _ timeoutSeconds: TimeInterval, _ cancellation: AgentCancellation) -> AgentResponse

    public static let supportedProtocolVersions: [String] = ["2025-03-26", "2024-11-05"]
    public static let maxInlineScreenshotBytes = 4 * 1024 * 1024
    public static let maxInputLineBytes = 16 * 1024 * 1024
    public static let maxBatchSize = 100

    private let backend: Backend
    private let serverVersion: String
    private let modeDescription: String
    private let defaultTimeoutSeconds: TimeInterval
    private let outputLock = NSLock()
    private let workerQueue = DispatchQueue(label: "sh.amr.hop.mcp.worker", qos: .userInitiated)
    private let callsLock = NSLock()
    /// Tool calls waiting or running, for `notifications/cancelled`.
    private var calls: [(id: JSONValue, cancellation: AgentCancellation)] = []

    public init(
        serverVersion: String = "1.0.0",
        modeDescription: String = "headless",
        defaultTimeoutSeconds: TimeInterval = 35.0,
        backend: @escaping Backend
    ) {
        self.serverVersion = serverVersion
        self.modeDescription = modeDescription
        self.defaultTimeoutSeconds = max(1.0, min(300.0, defaultTimeoutSeconds))
        self.backend = backend
    }

    // MARK: - Stdio Loop

    /// Runs the newline-delimited JSON-RPC 2.0 loop on `inputFD` → `outputFD` until EOF, `stopFD`
    /// becomes readable, or `shouldStop()` returns true.
    ///
    /// - Uses `poll()` on `inputFD` + optional self-pipe `stopFD` so `SIGTERM`/`SIGINT` wakes
    ///   the loop immediately without signal races, and non-blocking stdin (`EAGAIN`) never exits prematurely.
    /// - Runs `tools/call` on a dedicated serial worker queue so `ping`, `tools/list`, `initialize`,
    ///   and termination signals never freeze behind slow `browser_wait` or live consent approval prompts.
    public func runStdio(
        inputFD: Int32 = STDIN_FILENO,
        outputFD: Int32 = STDOUT_FILENO,
        stopFD: Int32 = -1,
        shouldStop: () -> Bool = { false }
    ) {
        var buffer: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 16_384)
        var discardingOversizedLine = false
        var stopSignalled = false
        let workerGroup = DispatchGroup()

        func findNewline(in bytes: [UInt8], from start: Int, count: Int) -> Int? {
            let len = count - start
            guard len > 0 else { return nil }
            return bytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return nil }
                let ptr = base.advanced(by: start)
                guard let hit = Darwin.memchr(ptr, Int32(0x0A), len) else { return nil }
                return start + ptr.distance(to: hit)
            }
        }

        func emitOversizeError() {
            writeLine(
                makeErrorResponse(id: .null, code: -32600, message: "Request exceeds maximum line size (\(Self.maxInputLineBytes) bytes)"),
                to: outputFD
            )
        }

        func dispatchLine(_ slice: ArraySlice<UInt8>) {
            var end = slice.endIndex
            if end > slice.startIndex, slice[slice.index(before: end)] == 0x0D {
                end = slice.index(before: end)
            }
            guard end > slice.startIndex else { return }
            let data = Data(slice[slice.startIndex..<end])

            let parsed: JSONValue
            do {
                parsed = try JSONDecoder().decode(JSONValue.self, from: data)
            } catch {
                writeLine(makeErrorResponse(id: .null, code: -32700, message: "Parse error: \(error.localizedDescription)"), to: outputFD)
                return
            }

            // Before anything queues: the calls to stop may be ahead of this line.
            cancelCalls(in: parsed)
            if requiresWorkerQueue(parsed) {
                let queued = queueCalls(in: parsed)
                workerGroup.enter()
                workerQueue.async { [self] in
                    defer {
                        callsLock.withLock { calls.removeAll { call in queued.contains { $0 === call.cancellation } } }
                        workerGroup.leave()
                    }
                    if let response = handleParsedMessage(parsed) {
                        writeLine(response, to: outputFD)
                    }
                }
            } else if let response = handleParsedMessage(parsed) {
                writeLine(response, to: outputFD)
            }
        }

        while !shouldStop() && !stopSignalled {
            var pollFDs: [pollfd] = [pollfd(fd: inputFD, events: Int16(POLLIN), revents: 0)]
            if stopFD >= 0 {
                pollFDs.append(pollfd(fd: stopFD, events: Int16(POLLIN), revents: 0))
            }
            let ready = pollFDs.withUnsafeMutableBufferPointer { buf in
                Darwin.poll(buf.baseAddress, nfds_t(buf.count), -1)
            }
            if ready < 0 {
                if errno == EINTR {
                    if shouldStop() {
                        stopSignalled = true
                        break
                    }
                    continue
                }
                break
            }
            if stopFD >= 0, (pollFDs[1].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                stopSignalled = true
                break
            }
            if shouldStop() {
                stopSignalled = true
                break
            }
            let inRevents = pollFDs[0].revents
            if (inRevents & Int16(POLLNVAL)) != 0 { break }
            if (inRevents & Int16(POLLIN | POLLHUP | POLLERR)) == 0 { continue }

            let n = Darwin.read(inputFD, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR {
                    if shouldStop() {
                        stopSignalled = true
                        break
                    }
                    continue
                }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    continue
                }
                break
            }
            if n == 0 {
                if discardingOversizedLine {
                    emitOversizeError()
                } else if !buffer.isEmpty {
                    dispatchLine(buffer[...])
                    buffer.removeAll(keepingCapacity: false)
                }
                break
            }

            // O(n) single-pass chunk scan using SIMD `memchr`: `buffer` never contains `\n`,
            // so we only scan newly read bytes in `chunk[pos..<n]`.
            var pos = 0
            while pos < n {
                if discardingOversizedLine {
                    guard let nl = findNewline(in: chunk, from: pos, count: n) else {
                        break
                    }
                    discardingOversizedLine = false
                    emitOversizeError()
                    pos = nl + 1
                    continue
                }

                if let nl = findNewline(in: chunk, from: pos, count: n) {
                    let lineLen = buffer.count + (nl - pos)
                    if lineLen > Self.maxInputLineBytes {
                        buffer.removeAll(keepingCapacity: false)
                        emitOversizeError()
                    } else if buffer.isEmpty {
                        dispatchLine(chunk[pos..<nl])
                    } else {
                        buffer.append(contentsOf: chunk[pos..<nl])
                        dispatchLine(buffer[...])
                        buffer.removeAll(keepingCapacity: true)
                    }
                    pos = nl + 1
                } else {
                    let remaining = n - pos
                    if buffer.count + remaining > Self.maxInputLineBytes {
                        discardingOversizedLine = true
                        buffer.removeAll(keepingCapacity: false)
                    } else {
                        buffer.append(contentsOf: chunk[pos..<n])
                    }
                    break
                }
            }
        }

        // On clean EOF, wait briefly for in-flight tool call responses to flush without stalling
        // indefinitely if an MCP host closes stdin during a long live approval wait.
        // On explicit termination (`stopFD` / `shouldStop`), exit immediately.
        if !stopSignalled && !shouldStop() {
            _ = workerGroup.wait(timeout: .now() + .seconds(10))
        }
    }

    /// Notes each tool call in a message, so it can be cancelled before its turn too.
    private func queueCalls(in message: JSONValue) -> [AgentCancellation] {
        let new = (message.arrayValue ?? [message]).compactMap { item in
            item["method"]?.stringValue == "tools/call" ? item["id"].map { (id: $0, cancellation: AgentCancellation()) } : nil
        }
        callsLock.withLock { calls += new }
        return new.map(\.cancellation)
    }

    private func cancelCalls(in message: JSONValue) {
        let items = message.arrayValue ?? [message]
        guard items.count <= Self.maxBatchSize else { return }
        for item in items where item["jsonrpc"]?.stringValue == "2.0" && item["id"] == nil
            && item["method"]?.stringValue == "notifications/cancelled" {
            item["params"]?["requestId"].flatMap(cancellation(for:))?.cancel()
        }
    }

    private func cancellation(for id: JSONValue) -> AgentCancellation? {
        callsLock.withLock { calls.first { $0.id == id }?.cancellation }
    }

    private func requiresWorkerQueue(_ parsed: JSONValue) -> Bool {
        switch parsed {
        case .object(let obj):
            return obj["method"]?.stringValue == "tools/call" && obj["id"] != nil
        case .array(let items):
            guard !items.isEmpty, items.count <= Self.maxBatchSize else { return false }
            return items.contains { item in
                item["method"]?.stringValue == "tools/call" && item["id"] != nil
            }
        default:
            return false
        }
    }

    private func writeLine(_ value: JSONValue, to fd: Int32) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var data = try? encoder.encode(value) else { return }
        data.append(0x0A)
        outputLock.lock()
        defer { outputLock.unlock() }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let w = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if w < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        let pr = Darwin.poll(&pfd, 1, 5000)
                        if pr <= 0 || (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                            return
                        }
                        continue
                    }
                    return
                }
                if w == 0 { return }
                sent += w
            }
        }
    }

    // MARK: - Single Message & Batch Handling (Testable In-Memory)

    /// Processes a single UTF-8 JSON-RPC 2.0 message line (single object or batch array).
    /// Returns `nil` for valid notifications (or batches containing only notifications).
    public func handleMessageData(_ data: Data) -> JSONValue? {
        let parsed: JSONValue
        do {
            parsed = try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            return makeErrorResponse(id: .null, code: -32700, message: "Parse error: \(error.localizedDescription)")
        }
        return handleParsedMessage(parsed)
    }

    private func handleParsedMessage(_ parsed: JSONValue) -> JSONValue? {
        if case .array(let items) = parsed {
            guard !items.isEmpty else {
                return makeErrorResponse(id: .null, code: -32600, message: "Invalid Request: empty batch")
            }
            guard items.count <= Self.maxBatchSize else {
                return makeErrorResponse(id: .null, code: -32600, message: "Invalid Request: batch exceeds maximum size (\(Self.maxBatchSize))")
            }
            var responses: [JSONValue] = []
            responses.reserveCapacity(items.count)
            for item in items {
                if let resp = handleSingleValue(item) {
                    responses.append(resp)
                }
            }
            return responses.isEmpty ? nil : .array(responses)
        }
        return handleSingleValue(parsed)
    }

    private static func isValidRequestID(_ id: JSONValue) -> Bool {
        switch id {
        case .string, .int:
            return true
        case .double(let d):
            return d.isFinite
        case .null, .bool, .array, .object:
            return false
        }
    }

    private func handleSingleValue(_ value: JSONValue) -> JSONValue? {
        guard let obj = value.objectValue else {
            return makeErrorResponse(id: .null, code: -32600, message: "Invalid Request: expected JSON object")
        }

        // Validate `id` whenever the key is present (MCP forbids `null`, and JSON-RPC forbids bool/array/object).
        let validatedID: JSONValue?
        if let rawID = obj["id"] {
            guard Self.isValidRequestID(rawID) else {
                return makeErrorResponse(id: .null, code: -32600, message: "Invalid Request: 'id' must be a string or number")
            }
            validatedID = rawID
        } else {
            validatedID = nil
        }

        guard obj["jsonrpc"]?.stringValue == "2.0",
              let method = obj["method"]?.stringValue, !method.isEmpty else {
            return makeErrorResponse(id: validatedID ?? .null, code: -32600, message: "Invalid Request: missing jsonrpc '2.0' or method")
        }

        // Valid JSON-RPC 2.0 notifications omit `id` and MUST NOT receive a response.
        guard let requestID = validatedID else {
            return nil
        }

        let params: [String: JSONValue]
        if let rawParams = obj["params"] {
            guard let paramsObj = rawParams.objectValue else {
                return makeErrorResponse(id: requestID, code: -32602, message: "Invalid params: expected JSON object")
            }
            params = paramsObj
        } else {
            params = [:]
        }

        switch method {
        case "initialize":
            let requested = params["protocolVersion"]?.stringValue ?? Self.supportedProtocolVersions[0]
            let negotiated = Self.supportedProtocolVersions.contains(requested) ? requested : Self.supportedProtocolVersions[0]
            return makeResultResponse(id: requestID, result: .object([
                "protocolVersion": .string(negotiated),
                "capabilities": .object([
                    "tools": .object(["listChanged": .bool(false)]),
                ]),
                "serverInfo": .object([
                    "name": .string("hop"),
                    "version": .string(serverVersion),
                ]),
                "instructions": .string(
                    "Native macOS WebKit browser powered by Hop (\(modeDescription) mode). " +
                    "Start with browser_open, inspect compact accessibility trees via browser_snapshot(interactiveOnly: true), " +
                    "and interact using @e1 refs. Re-snapshot if a command returns stale_ref."
                ),
            ]))

        case "ping":
            return makeResultResponse(id: requestID, result: .object([:]))

        case "tools/list":
            return makeResultResponse(id: requestID, result: .object([
                "tools": .array(Self.toolDefinitions),
            ]))

        case "tools/call":
            guard let toolName = params["name"]?.stringValue, !toolName.isEmpty else {
                return makeErrorResponse(id: requestID, code: -32602, message: "Missing required parameter 'name'")
            }
            let args: [String: JSONValue]
            if let rawArgs = params["arguments"] {
                guard let argsObj = rawArgs.objectValue else {
                    return makeErrorResponse(id: requestID, code: -32602, message: "Invalid params: 'arguments' must be a JSON object")
                }
                args = argsObj
            } else {
                args = [:]
            }
            // A cancelled call gets no reply.
            let cancellation = cancellation(for: requestID) ?? AgentCancellation()
            guard !cancellation.isCancelled else { return nil }
            let response = handleToolCall(id: requestID, name: toolName, arguments: args, cancellation: cancellation)
            return cancellation.isCancelled ? nil : response

        default:
            return makeErrorResponse(id: requestID, code: -32601, message: "Method not found: \(method)")
        }
    }

    // MARK: - Tool Dispatch

    private func handleToolCall(id: JSONValue, name: String, arguments: [String: JSONValue], cancellation: AgentCancellation) -> JSONValue {
        var rpcParams: [String: JSONValue] = [:]
        if name != "browser_tabs", let tab = arguments["tab"]?.stringValue, !tab.isEmpty {
            rpcParams["tab"] = .string(tab)
        }

        let method: String
        var autoStart = false
        var requestTimeout = defaultTimeoutSeconds

        switch name {
        case "browser_open":
            guard let url = arguments["url"]?.stringValue, !url.isEmpty else {
                return makeToolError(id: id, message: "[invalid_params] browser_open requires 'url'")
            }
            autoStart = true
            method = "open"
            rpcParams["url"] = .string(url)
            if let newTab = arguments["newTab"]?.boolValue { rpcParams["newTab"] = .bool(newTab) }
            if let debug = arguments["debug"]?.boolValue { rpcParams["debug"] = .bool(debug) }
            rpcParams["timeout"] = .double(max(1.0, defaultTimeoutSeconds - 2.0))

        case "browser_tabs":
            let action = (arguments["action"]?.stringValue ?? "list").lowercased()
            switch action {
            case "list":
                method = "tabs"
            case "select":
                guard let tabID = arguments["tab"]?.stringValue, !tabID.isEmpty else {
                    return makeToolError(id: id, message: "[invalid_params] browser_tabs(action: 'select') requires 'tab'")
                }
                method = "tab"
                rpcParams["id"] = .string(tabID)
            case "close":
                method = "close"
                if let tabID = arguments["tab"]?.stringValue, !tabID.isEmpty {
                    rpcParams["id"] = .string(tabID)
                }
            case "show":
                method = "show"
                if let tabID = arguments["tab"]?.stringValue, !tabID.isEmpty {
                    rpcParams["tab"] = .string(tabID)
                }
            default:
                return makeToolError(id: id, message: "[invalid_params] Unknown browser_tabs action '\(action)' (expected list, select, close, or show)")
            }

        case "browser_navigate":
            let action = (arguments["action"]?.stringValue ?? "").lowercased()
            guard ["back", "forward", "reload"].contains(action) else {
                return makeToolError(id: id, message: "[invalid_params] browser_navigate requires action: back, forward, or reload")
            }
            method = action
            rpcParams["timeout"] = .double(max(1.0, defaultTimeoutSeconds - 2.0))

        case "browser_snapshot":
            method = "snapshot"
            if let v = arguments["interactiveOnly"]?.boolValue { rpcParams["interactiveOnly"] = .bool(v) }
            if let v = arguments["compact"]?.boolValue { rpcParams["compact"] = .bool(v) }
            if let v = arguments["selector"]?.stringValue { rpcParams["selector"] = .string(v) }
            if let v = arguments["maxDepth"]?.intValue { rpcParams["maxDepth"] = .int(v) }
            if let v = arguments["maxChars"]?.intValue { rpcParams["maxChars"] = .int(v) }

        case "browser_text":
            method = "text"
            if let v = arguments["reader"]?.boolValue { rpcParams["reader"] = .bool(v) }
            if let v = arguments["selector"]?.stringValue { rpcParams["selector"] = .string(v) }
            if let v = arguments["maxChars"]?.intValue { rpcParams["maxChars"] = .int(v) }

        case "browser_click":
            guard let target = arguments["target"]?.stringValue, !target.isEmpty else {
                return makeToolError(id: id, message: "[invalid_params] browser_click requires 'target'")
            }
            method = "click"
            rpcParams["target"] = .string(target)
            if let v = arguments["button"]?.stringValue { rpcParams["button"] = .string(v) }
            if let v = arguments["clickCount"]?.intValue { rpcParams["clickCount"] = .int(v) }
            if let v = arguments["trusted"]?.boolValue { rpcParams["trusted"] = .bool(v) }

        case "browser_hover":
            guard let target = arguments["target"]?.stringValue, !target.isEmpty else {
                return makeToolError(id: id, message: "[invalid_params] browser_hover requires 'target'")
            }
            method = "hover"
            rpcParams["target"] = .string(target)

        case "browser_check":
            guard let target = arguments["target"]?.stringValue, !target.isEmpty else {
                return makeToolError(id: id, message: "[invalid_params] browser_check requires 'target'")
            }
            method = "check"
            rpcParams["target"] = .string(target)
            rpcParams["checked"] = .bool(arguments["checked"]?.boolValue ?? true)

        case "browser_upload":
            guard let target = arguments["target"]?.stringValue, !target.isEmpty,
                  let rawPath = arguments["path"]?.stringValue, !rawPath.isEmpty else {
                return makeToolError(id: id, message: "[invalid_params] browser_upload requires 'target' and 'path'")
            }
            method = "upload"
            rpcParams["target"] = .string(target)
            rpcParams["path"] = .string(URL(fileURLWithPath: (rawPath as NSString).expandingTildeInPath).path)

        case "browser_dialog":
            let action = (arguments["action"]?.stringValue ?? "list").lowercased()
            method = "dialog"
            switch action {
            case "list":
                break
            case "clear":
                rpcParams["clear"] = .bool(true)
            case "accept", "dismiss":
                rpcParams["action"] = .string(action)
                if let text = arguments["text"]?.stringValue {
                    rpcParams["text"] = .string(text)
                }
            default:
                return makeToolError(id: id, message: "[invalid_params] Unknown browser_dialog action '\(action)' (expected list, accept, dismiss, or clear)")
            }

        case "browser_pdf":
            let mode = (arguments["mode"]?.stringValue ?? "text").lowercased()
            guard ["text", "outline", "fields"].contains(mode) else {
                return makeToolError(id: id, message: "[invalid_params] browser_pdf mode must be 'text', 'outline', or 'fields'")
            }
            method = "pdf"
            rpcParams["mode"] = .string(mode)

        case "browser_cookies":
            let action = (arguments["action"]?.stringValue ?? "list").lowercased()
            guard action == "list" || action == "clear" else {
                return makeToolError(id: id, message: "[invalid_params] Unknown browser_cookies action '\(action)' (expected list or clear)")
            }
            method = "cookies"
            rpcParams["action"] = .string(action)

        case "browser_debug":
            let action = (arguments["action"]?.stringValue ?? "status").lowercased()
            method = "debug"
            switch action {
            case "status":
                rpcParams["status"] = .bool(true)
            case "on":
                rpcParams["enabled"] = .bool(true)
            case "off":
                rpcParams["enabled"] = .bool(false)
            default:
                return makeToolError(id: id, message: "[invalid_params] Unknown browser_debug action '\(action)' (expected status, on, or off)")
            }

        case "browser_fill":
            guard let target = arguments["target"]?.stringValue, !target.isEmpty,
                  let value = arguments["value"]?.stringValue else {
                return makeToolError(id: id, message: "[invalid_params] browser_fill requires 'target' and 'value'")
            }
            method = "fill"
            rpcParams["target"] = .string(target)
            rpcParams["value"] = .string(value)

        case "browser_type":
            guard let text = arguments["text"]?.stringValue else {
                return makeToolError(id: id, message: "[invalid_params] browser_type requires 'text'")
            }
            method = "type"
            rpcParams["text"] = .string(text)

        case "browser_press":
            guard let key = arguments["key"]?.stringValue, !key.isEmpty else {
                return makeToolError(id: id, message: "[invalid_params] browser_press requires 'key'")
            }
            method = "press"
            rpcParams["key"] = .string(key)
            if let trusted = arguments["trusted"]?.boolValue { rpcParams["trusted"] = .bool(trusted) }

        case "browser_select":
            guard let target = arguments["target"]?.stringValue, !target.isEmpty,
                  let value = arguments["value"]?.stringValue else {
                return makeToolError(id: id, message: "[invalid_params] browser_select requires 'target' and 'value'")
            }
            method = "select"
            rpcParams["target"] = .string(target)
            rpcParams["value"] = .string(value)

        case "browser_scroll":
            method = "scroll"
            if let dir = arguments["direction"]?.stringValue { rpcParams["direction"] = .string(dir) }
            if let target = arguments["target"]?.stringValue { rpcParams["target"] = .string(target) }
            if let amount = arguments["amount"]?.intValue { rpcParams["amount"] = .int(amount) }

        case "browser_wait":
            method = "wait"
            let kind = arguments["kind"]?.stringValue ?? "load"
            rpcParams["kind"] = .string(kind)
            if let v = arguments["value"]?.stringValue { rpcParams["value"] = .string(v) }
            let rawTimeout = arguments["timeout"]?.doubleValue ?? min(20.0, max(1.0, defaultTimeoutSeconds - 2.0))
            let safeTimeout = rawTimeout.isFinite ? max(0.5, min(60.0, rawTimeout)) : 20.0
            rpcParams["timeout"] = .double(safeTimeout)
            // Give the socket transport enough headroom beyond the requested wait duration
            // (and beyond the server's +5s handler buffer) so a valid 60s wait never hits a 35s client timeout.
            requestTimeout = max(defaultTimeoutSeconds, safeTimeout + 8.0)

        case "browser_screenshot":
            // Intentionally does not accept a caller-supplied filesystem `path` so `readOnlyHint: true`
            // is strictly honest and a prompt-injected page can never overwrite arbitrary files.
            method = "screenshot"
            if let full = arguments["fullPage"]?.boolValue { rpcParams["fullPage"] = .bool(full) }
            if let element = arguments["element"]?.stringValue { rpcParams["element"] = .string(element) }
            if let retina = arguments["retina"]?.boolValue { rpcParams["retina"] = .bool(retina) }

        case "browser_console":
            method = "console"
            if let lvl = arguments["level"]?.stringValue { rpcParams["level"] = .string(lvl) }
            if let clear = arguments["clear"]?.boolValue { rpcParams["clear"] = .bool(clear) }

        case "browser_network":
            method = "network"
            if let failed = arguments["failedOnly"]?.boolValue { rpcParams["failedOnly"] = .bool(failed) }
            if let clear = arguments["clear"]?.boolValue { rpcParams["clear"] = .bool(clear) }

        case "browser_eval":
            guard let expr = arguments["expression"]?.stringValue, !expr.isEmpty else {
                return makeToolError(id: id, message: "[invalid_params] browser_eval requires 'expression'")
            }
            method = "eval"
            rpcParams["expression"] = .string(expr)
            rpcParams["timeout"] = .double(max(1.0, defaultTimeoutSeconds - 2.0))

        case "browser_page_tools":
            let action = (arguments["action"]?.stringValue ?? "list").lowercased()
            switch action {
            case "list":
                method = "list_tools"
            case "call":
                guard let toolName = arguments["name"]?.stringValue, !toolName.isEmpty else {
                    return makeToolError(id: id, message: "[invalid_params] browser_page_tools(action: 'call') requires 'name'")
                }
                method = "call_tool"
                rpcParams["name"] = .string(toolName)
                rpcParams["timeout"] = .double(max(1.0, defaultTimeoutSeconds - 2.0))
                if let callArgs = arguments["arguments"] {
                    guard case .object = callArgs else {
                        return makeToolError(id: id, message: "[invalid_params] 'arguments' must be a JSON object")
                    }
                    rpcParams["arguments"] = callArgs
                }
            default:
                return makeToolError(id: id, message: "[invalid_params] Unknown browser_page_tools action '\(action)' (expected list or call)")
            }

        default:
            return makeErrorResponse(id: id, code: -32602, message: "Unknown tool '\(name)'")
        }

        let rpcReq = AgentRequest(method: method, params: rpcParams)
        let response = backend(rpcReq, autoStart, requestTimeout, cancellation)
        if !response.ok {
            let code = response.error?.code ?? "error"
            let msg = Self.adaptTextForMCP(response.error?.message ?? "Request failed")
            return makeToolError(id: id, message: "[\(code)] \(msg)")
        }

        return formatToolSuccess(
            id: id,
            toolName: name,
            result: response.result ?? .object(["ok": .bool(true)])
        )
    }

    private static func adaptTextForMCP(_ text: String) -> String {
        text
            .replacingOccurrences(of: "run 'hop snapshot'", with: "call browser_snapshot")
            .replacingOccurrences(of: "Run 'hop debug on --live'", with: "Call browser_debug(action: 'on')")
            .replacingOccurrences(of: "run 'hop show --live' first", with: "call browser_tabs(action: 'show') first")
            .replacingOccurrences(of: "reveal the tab first with 'hop show'", with: "reveal the tab first with browser_tabs(action: 'show')")
            .replacingOccurrences(of: "Open one with 'hop open <url> --live'.", with: "Call browser_open first.")
            .replacingOccurrences(of: "Run 'hop connect --live' first.", with: "Reconnect the Hop MCP server to re-approve access in Hop.")
            .replacingOccurrences(of: "use 'hop pdf text', 'hop pdf outline', or 'hop pdf fields'", with: "call browser_pdf(mode: 'text' | 'outline' | 'fields')")
    }

    private func formatToolSuccess(
        id: JSONValue,
        toolName: String,
        result: JSONValue
    ) -> JSONValue {
        var content: [JSONValue] = []

        switch toolName {
        case "browser_snapshot":
            let title = result["title"]?.stringValue ?? ""
            let url = result["url"]?.stringValue ?? ""
            let tree = Self.adaptTextForMCP(result["tree"]?.stringValue ?? "")
            let header = "# \(title.isEmpty ? "(untitled)" : title) — \(url)"
            let body = tree.isEmpty ? header : "\(header)\n\(tree)"
            content.append(.object(["type": .string("text"), "text": .string(body)]))

        case "browser_text":
            let text = Self.adaptTextForMCP(result["text"]?.stringValue ?? "")
            content.append(.object(["type": .string("text"), "text": .string(text)]))

        case "browser_pdf":
            if let text = result["text"]?.stringValue {
                content.append(.object(["type": .string("text"), "text": .string(text)]))
            } else {
                content.append(.object(["type": .string("text"), "text": .string(result.prettyString())]))
            }

        case "browser_screenshot":
            let path = result["path"]?.stringValue ?? ""
            let w = result["width"]?.intValue ?? 0
            let h = result["height"]?.intValue ?? 0
            let bytes = result["bytes"]?.intValue ?? 0
            var inlined = false
            var fallbackReason = "saved to temp file \(path)"
            if !path.isEmpty {
                let url = URL(fileURLWithPath: path)
                let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? bytes
                if fileSize > Self.maxInlineScreenshotBytes {
                    fallbackReason = "exceeded \(Self.maxInlineScreenshotBytes)-byte inline limit; saved to temp file \(path)"
                } else if let data = try? Data(contentsOf: url) {
                    if data.count <= Self.maxInlineScreenshotBytes {
                        inlined = true
                        try? FileManager.default.removeItem(at: url)
                        content.append(.object([
                            "type": .string("text"),
                            "text": .string("Screenshot captured (\(w)x\(h), \(bytes) bytes)"),
                        ]))
                        content.append(.object([
                            "type": .string("image"),
                            "data": .string(data.base64EncodedString()),
                            "mimeType": .string("image/png"),
                        ]))
                    } else {
                        fallbackReason = "exceeded \(Self.maxInlineScreenshotBytes)-byte inline limit; saved to temp file \(path)"
                    }
                } else {
                    fallbackReason = "could not read screenshot file at \(path)"
                }
            }
            if !inlined {
                content.append(.object([
                    "type": .string("text"),
                    "text": .string("Screenshot \(fallbackReason) (\(w)x\(h), \(bytes) bytes)"),
                ]))
            }

        default:
            content.append(.object([
                "type": .string("text"),
                "text": .string(result.prettyString()),
            ]))
        }

        return makeResultResponse(id: id, result: .object([
            "content": .array(content),
            "isError": .bool(false),
        ]))
    }

    // MARK: - JSON-RPC Envelope Builders

    private func makeResultResponse(id: JSONValue, result: JSONValue) -> JSONValue {
        .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "result": result,
        ])
    }

    private func makeErrorResponse(id: JSONValue, code: Int, message: String) -> JSONValue {
        .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "error": .object([
                "code": .int(code),
                "message": .string(message),
            ]),
        ])
    }

    private func makeToolError(id: JSONValue, message: String) -> JSONValue {
        makeResultResponse(id: id, result: .object([
            "content": .array([
                .object(["type": .string("text"), "text": .string(message)]),
            ]),
            "isError": .bool(true),
        ]))
    }

    // MARK: - MCP Tool Schema Definitions

    private static func schema(
        properties: [String: JSONValue],
        required: [String] = []
    ) -> JSONValue {
        var obj: [String: JSONValue] = [
            "type": .string("object"),
            "properties": .object(properties),
            "additionalProperties": .bool(false),
        ]
        if !required.isEmpty {
            obj["required"] = .array(required.map { .string($0) })
        }
        return .object(obj)
    }

    private static func prop(_ type: String, _ description: String, enumValues: [String]? = nil) -> JSONValue {
        var obj: [String: JSONValue] = [
            "type": .string(type),
            "description": .string(description),
        ]
        if let enumValues {
            obj["enum"] = .array(enumValues.map { .string($0) })
        }
        return .object(obj)
    }

    private static func tool(
        name: String,
        description: String,
        inputSchema: JSONValue,
        readOnly: Bool = false
    ) -> JSONValue {
        .object([
            "name": .string(name),
            "description": .string(description),
            "inputSchema": inputSchema,
            "annotations": .object([
                "readOnlyHint": .bool(readOnly),
                "openWorldHint": .bool(true),
            ]),
        ])
    }

    public static let toolDefinitions: [JSONValue] = [
        tool(
            name: "browser_open",
            description: "Open a URL in Hop (auto-starts an isolated headless session unless running in --live mode).",
            inputSchema: schema(properties: [
                "url": prop("string", "URL to open (e.g. http://localhost:3000 or https://example.com)"),
                "newTab": prop("boolean", "Open in a new tab instead of navigating the active tab"),
                "debug": prop("boolean", "Enable opt-in console/network capture on a live Hop tab"),
                "tab": prop("string", "Optional target tab ID"),
            ], required: ["url"])
        ),
        tool(
            name: "browser_tabs",
            description: "List, select, close, or reveal (show) browser tabs in the current session.",
            inputSchema: schema(properties: [
                "action": prop("string", "Tab action", enumValues: ["list", "select", "close", "show"]),
                "tab": prop("string", "Tab ID for select, close, or show"),
            ])
        ),
        tool(
            name: "browser_navigate",
            description: "Navigate back, forward, or reload the current tab.",
            inputSchema: schema(properties: [
                "action": prop("string", "Navigation action", enumValues: ["back", "forward", "reload"]),
                "tab": prop("string", "Optional target tab ID"),
            ], required: ["action"])
        ),
        tool(
            name: "browser_snapshot",
            description: "Return a compact ARIA accessibility tree with deterministic @e1 element refs.",
            inputSchema: schema(properties: [
                "interactiveOnly": prop("boolean", "Include only interactive controls (lowest token usage)"),
                "compact": prop("boolean", "Omit empty structural wrappers"),
                "selector": prop("string", "Optional CSS selector scoping the snapshot subtree"),
                "maxDepth": prop("integer", "Maximum depth (0–64; emitted tree depth for full snapshots [default 24], or DOM depth when interactiveOnly is true)"),
                "maxChars": prop("integer", "Maximum output characters (500–250000, default 40000)"),
                "tab": prop("string", "Optional target tab ID"),
            ]),
            readOnly: true
        ),
        tool(
            name: "browser_text",
            description: "Extract clean article text (reader mode) or visible text from the page.",
            inputSchema: schema(properties: [
                "reader": prop("boolean", "Extract main article body using Reader scoring"),
                "selector": prop("string", "Optional CSS selector to extract text from"),
                "maxChars": prop("integer", "Maximum output characters"),
                "tab": prop("string", "Optional target tab ID"),
            ]),
            readOnly: true
        ),
        tool(
            name: "browser_click",
            description: "Click an element by @e1 ref or CSS selector.",
            inputSchema: schema(properties: [
                "target": prop("string", "Element @ref (from browser_snapshot) or CSS selector"),
                "button": prop("string", "Mouse button", enumValues: ["left", "right", "middle"]),
                "clickCount": prop("integer", "Click count (1 for single, 2 for double, 3 for triple)"),
                "trusted": prop("boolean", "Dispatch a native macOS NSEvent click (isTrusted=true)"),
                "tab": prop("string", "Optional target tab ID"),
            ], required: ["target"])
        ),
        tool(
            name: "browser_hover",
            description: "Move pointer over an element by @e1 ref or CSS selector (fires pointerover/mouseover/mouseenter/mousemove).",
            inputSchema: schema(properties: [
                "target": prop("string", "Element @ref (from browser_snapshot) or CSS selector"),
                "tab": prop("string", "Optional target tab ID"),
            ], required: ["target"])
        ),
        tool(
            name: "browser_check",
            description: "Set a checkbox, radio button, or ARIA switch to checked or unchecked.",
            inputSchema: schema(properties: [
                "target": prop("string", "Checkbox/radio/switch @ref or CSS selector"),
                "checked": prop("boolean", "Desired checked state (default true)"),
                "tab": prop("string", "Optional target tab ID"),
            ], required: ["target"])
        ),
        tool(
            name: "browser_upload",
            description: "Attach a local file (inside temp dir, approved --allow-file roots, or headless cwd) to an <input type='file'>.",
            inputSchema: schema(properties: [
                "target": prop("string", "File input @ref or CSS selector"),
                "path": prop("string", "Local file path to upload"),
                "tab": prop("string", "Optional target tab ID"),
            ], required: ["target", "path"])
        ),
        tool(
            name: "browser_dialog",
            description: "Arm the response for the next JavaScript alert/confirm/prompt dialog, list handled dialog history, or clear history.",
            inputSchema: schema(properties: [
                "action": prop("string", "Dialog action (default 'list')", enumValues: ["list", "accept", "dismiss", "clear"]),
                "text": prop("string", "Optional prompt response text when action is 'accept'"),
                "tab": prop("string", "Optional target tab ID"),
            ])
        ),
        tool(
            name: "browser_fill",
            description: "Fill an input, textarea, or contenteditable editor with text.",
            inputSchema: schema(properties: [
                "target": prop("string", "Element @ref or CSS selector"),
                "value": prop("string", "Text to fill"),
                "tab": prop("string", "Optional target tab ID"),
            ], required: ["target", "value"])
        ),
        tool(
            name: "browser_type",
            description: "Type text sequentially into the currently focused element.",
            inputSchema: schema(properties: [
                "text": prop("string", "Text to type"),
                "tab": prop("string", "Optional target tab ID"),
            ], required: ["text"])
        ),
        tool(
            name: "browser_press",
            description: "Press a key or shortcut (e.g. Enter, Tab, Escape, Cmd+K). Use trusted=true for native focus traversal or textarea newlines (live mode blocks trusted Cmd/Ctrl/Option chords).",
            inputSchema: schema(properties: [
                "key": prop("string", "Key name or modifier combo (e.g. Enter, Tab, Shift+Tab, Cmd+A)"),
                "trusted": prop("boolean", "Dispatch a native macOS NSEvent key press"),
                "tab": prop("string", "Optional target tab ID"),
            ], required: ["key"])
        ),
        tool(
            name: "browser_select",
            description: "Select an option in a <select> dropdown by value or label.",
            inputSchema: schema(properties: [
                "target": prop("string", "Select element @ref or CSS selector"),
                "value": prop("string", "Option value or visible text"),
                "tab": prop("string", "Optional target tab ID"),
            ], required: ["target", "value"])
        ),
        tool(
            name: "browser_scroll",
            description: "Scroll the page in a direction or scroll a specific element into view.",
            inputSchema: schema(properties: [
                "direction": prop("string", "Scroll direction", enumValues: ["up", "down", "left", "right", "top", "bottom"]),
                "target": prop("string", "Optional element @ref or CSS selector to scroll into view"),
                "amount": prop("integer", "Scroll distance in pixels"),
                "tab": prop("string", "Optional target tab ID"),
            ])
        ),
        tool(
            name: "browser_wait",
            description: "Wait for page load, network idle, a CSS selector, text, URL glob, or fixed milliseconds.",
            inputSchema: schema(properties: [
                "kind": prop("string", "Wait condition", enumValues: ["load", "idle", "selector", "text", "url", "ms"]),
                "value": prop("string", "Selector, text, URL pattern, or millisecond count"),
                "timeout": prop("number", "Timeout in seconds (0.5–60)"),
                "tab": prop("string", "Optional target tab ID"),
            ], required: ["kind"]),
            readOnly: true
        ),
        tool(
            name: "browser_screenshot",
            description: "Capture a 1x logical-pixel PNG screenshot (or 2x with retina: true) of the viewport, full page, or a specific element and return it inline.",
            inputSchema: schema(properties: [
                "fullPage": prop("boolean", "Capture the full scrollable page"),
                "element": prop("string", "Optional element @ref or CSS selector to crop to"),
                "retina": prop("boolean", "Capture physical 2x Retina pixels instead of 1x logical pixels (default false)"),
                "tab": prop("string", "Optional target tab ID"),
            ]),
            readOnly: true
        ),
        tool(
            name: "browser_pdf",
            description: "Read text, outline (table of contents), or form fields from the current PDF or rendered page.",
            inputSchema: schema(properties: [
                "mode": prop("string", "PDF inspection mode (default 'text')", enumValues: ["text", "outline", "fields"]),
                "tab": prop("string", "Optional target tab ID"),
            ]),
            readOnly: true
        ),
        tool(
            name: "browser_cookies",
            description: "List cookie metadata (names, domains, paths, flags; never raw values) or clear cookies for the active tab's host.",
            inputSchema: schema(properties: [
                "action": prop("string", "Cookie action (default 'list')", enumValues: ["list", "clear"]),
                "tab": prop("string", "Optional target tab ID"),
            ])
        ),
        tool(
            name: "browser_debug",
            description: "Check or toggle opt-in console/network capture and WebMCP shim on a tab (requires --debug approval in live mode).",
            inputSchema: schema(properties: [
                "action": prop("string", "Debug action (default 'status')", enumValues: ["status", "on", "off"]),
                "tab": prop("string", "Optional target tab ID"),
            ])
        ),
        tool(
            name: "browser_console",
            description: "Read captured page console logs, warnings, and uncaught errors.",
            inputSchema: schema(properties: [
                "level": prop("string", "Filter by console level", enumValues: ["all", "log", "info", "warn", "error", "debug"]),
                "clear": prop("boolean", "Clear the console buffer after reading"),
                "tab": prop("string", "Optional target tab ID"),
            ])
        ),
        tool(
            name: "browser_network",
            description: "Read captured fetch and XMLHttpRequest network activity.",
            inputSchema: schema(properties: [
                "failedOnly": prop("boolean", "Return only failed or non-2xx requests"),
                "clear": prop("boolean", "Clear the network buffer after reading"),
                "tab": prop("string", "Optional target tab ID"),
            ])
        ),
        tool(
            name: "browser_eval",
            description: "Evaluate a JavaScript expression or statement in the page context (when allowed by session policy).",
            inputSchema: schema(properties: [
                "expression": prop("string", "JavaScript expression or statements to evaluate"),
                "tab": prop("string", "Optional target tab ID"),
            ], required: ["expression"])
        ),
        tool(
            name: "browser_page_tools",
            description: "List or invoke experimental WebMCP tools declared by the page (navigator.modelContext / document.modelContext / <form toolname>).",
            inputSchema: schema(properties: [
                "action": prop("string", "Action to perform", enumValues: ["list", "call"]),
                "name": prop("string", "WebMCP tool name (required for action: 'call')"),
                "arguments": prop("object", "JSON object arguments for the WebMCP tool"),
                "tab": prop("string", "Optional target tab ID"),
            ], required: ["action"])
        ),
    ]
}
