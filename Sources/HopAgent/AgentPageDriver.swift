import AppKit
import Foundation
import PDFKit
import WebKit

/// Drives any `WKWebView` (headless daemon or live Hop tab) using an isolated `WKContentWorld`.
public final class AgentPageDriver {
    public static let agentWorld = WKContentWorld.world(name: "hop-agent")

    public init() {}

    /// Builds the opt-in `.page`-world console/network ring-buffer `WKUserScript`.
    /// Never registers any `WKScriptMessageHandler` in `.page` world.
    public static func makeDebugObserverUserScript() -> WKUserScript {
        WKUserScript(
            source: AgentScripts.debugObserverScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        )
    }

    /// Installs the opt-in `.page`-world console/network ring buffer onto a `WKUserContentController`.
    /// Never registers any `WKScriptMessageHandler` in `.page` world.
    public static func installDebugObserver(on controller: WKUserContentController) {
        controller.addUserScript(makeDebugObserverUserScript())
    }

    /// Injects the opt-in `.page`-world console/network ring buffer into an already-loaded document.
    public static func injectDebugObserverNow(on webView: WKWebView) async {
        _ = try? await webView.callAsyncJavaScript(
            AgentScripts.debugObserverScript,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
    }

    /// Disables and cleans up the `.page`-world debug observer in the currently loaded document.
    public static func disableDebugObserverNow(on webView: WKWebView) async {
        _ = try? await webView.callAsyncJavaScript(
            AgentScripts.disableDebugObserverScript,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
    }

    // MARK: - Observation

    public func snapshot(on webView: WKWebView, options: SnapshotOptions) async throws -> SnapshotResult {
        let raw = try await runAgentJS(
            webView,
            body: AgentScripts.snapshotScript,
            arguments: [
                "interactiveOnly": options.interactiveOnly,
                "compact": options.compact,
                "selector": options.selector ?? NSNull(),
                "maxDepth": options.maxDepth,
                "maxChars": options.maxChars,
            ]
        )
        let dict = try requireOKObject(raw)
        return SnapshotResult(
            url: dict["url"]?.stringValue ?? webView.url?.absoluteString ?? "",
            title: dict["title"]?.stringValue ?? webView.title ?? "",
            tree: dict["tree"]?.stringValue ?? "",
            refsCount: dict["refsCount"]?.intValue ?? 0,
            truncated: dict["truncated"]?.boolValue ?? false
        )
    }

    public func text(on webView: WKWebView, reader: Bool, selector: String?, maxChars: Int = 60_000) async throws -> JSONValue {
        let raw = try await runAgentJS(
            webView,
            body: AgentScripts.textScript,
            arguments: [
                "reader": reader,
                "selector": selector ?? NSNull(),
                "maxChars": max(500, min(250_000, maxChars)),
            ]
        )
        let dict = try requireOKObject(raw)
        return .object([
            "url": dict["url"] ?? .string(webView.url?.absoluteString ?? ""),
            "title": dict["title"] ?? .string(webView.title ?? ""),
            "mode": dict["mode"] ?? .string("plain"),
            "text": dict["text"] ?? .string(""),
            "truncated": dict["truncated"] ?? .bool(false),
        ])
    }

    public func screenshot(on webView: WKWebView, to outputURL: URL, fullPage: Bool, target: String?) async throws -> JSONValue {
        let config = WKSnapshotConfiguration()
        config.afterScreenUpdates = true

        if let target, !target.isEmpty {
            let raw = try await runAgentJS(webView, body: AgentScripts.elementBoundsScript, arguments: ["target": target])
            let dict = try requireOKObject(raw)
            let x = dict["x"]?.doubleValue ?? 0
            let y = dict["y"]?.doubleValue ?? 0
            let w = dict["width"]?.doubleValue ?? 0
            let h = dict["height"]?.doubleValue ?? 0
            let clipped = CGRect(x: x, y: y, width: w, height: h).intersection(webView.bounds)
            guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else {
                throw AgentError.invalidParams("Element has zero visible area inside viewport and cannot be screenshotted")
            }
            config.rect = clipped
        } else if fullPage {
            let dims = try await runAgentJS(webView, body: AgentScripts.documentSizeScript, arguments: [:])
            if let obj = dims.objectValue,
               let w = obj["width"]?.doubleValue, let h = obj["height"]?.doubleValue,
               w > 0, h > 0 {
                let cappedW = min(w, 4096)
                let cappedH = min(h, 16_384)
                config.rect = CGRect(x: 0, y: 0, width: cappedW, height: cappedH)
            }
        }

        let image: NSImage
        do {
            image = try await webView.takeSnapshot(configuration: config)
        } catch {
            throw AgentError.internalError("Screenshot failed: \(error.localizedDescription)")
        }

        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            throw AgentError.internalError("Failed to encode screenshot as PNG")
        }

        let parent = outputURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try png.write(to: outputURL, options: .atomic)
        return .object([
            "path": .string(outputURL.path),
            "bytes": .int(png.count),
            "width": .int(bitmap.pixelsWide),
            "height": .int(bitmap.pixelsHigh),
        ])
    }

    public func pdf(on webView: WKWebView, mode: String, outputURL: URL? = nil, cachedPDFData: Data? = nil) async throws -> JSONValue {
        let data: Data
        if let cachedPDFData {
            data = cachedPDFData
        } else {
            do {
                data = try await webView.pdf()
            } catch {
                throw AgentError.internalError("Failed to render PDF from page: \(error.localizedDescription)")
            }
        }

        if mode == "save" {
            guard let outputURL else {
                throw AgentError.invalidParams("pdf save requires an output file path")
            }
            try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: outputURL, options: .atomic)
            return .object(["path": .string(outputURL.path), "bytes": .int(data.count)])
        }

        guard let document = PDFDocument(data: data) else {
            throw AgentError.internalError("Unable to parse PDF document")
        }

        switch mode {
        case "text":
            var pages: [String] = []
            for idx in 0..<document.pageCount {
                if let pageText = document.page(at: idx)?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !pageText.isEmpty {
                    pages.append(pageText)
                }
            }
            return .object([
                "pageCount": .int(document.pageCount),
                "text": .string(pages.joined(separator: "\n\n")),
            ])

        case "outline":
            func walk(_ node: PDFOutline?, depth: Int) -> [JSONValue] {
                guard let node, depth < 12 else { return [] }
                var out: [JSONValue] = []
                for i in 0..<node.numberOfChildren {
                    guard let child = node.child(at: i) else { continue }
                    let label = (child.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let pageIdx = child.destination?.page.map { document.index(for: $0) }
                    out.append(.object([
                        "title": .string(label),
                        "page": pageIdx.map { .int($0 + 1) } ?? .null,
                        "children": .array(walk(child, depth: depth + 1)),
                    ]))
                }
                return out
            }
            return .object([
                "pageCount": .int(document.pageCount),
                "outline": .array(walk(document.outlineRoot, depth: 0)),
            ])

        case "fields":
            var fields: [JSONValue] = []
            for idx in 0..<document.pageCount {
                guard let page = document.page(at: idx) else { continue }
                for ann in page.annotations where ann.type == "Widget" {
                    fields.append(.object([
                        "page": .int(idx + 1),
                        "name": .string(ann.fieldName ?? ""),
                        "value": .string(ann.widgetStringValue ?? ""),
                    ]))
                }
            }
            return .object([
                "pageCount": .int(document.pageCount),
                "fields": .array(fields),
            ])

        default:
            throw AgentError.invalidParams("Unknown pdf mode '\(mode)' (expected text, outline, fields, or save)")
        }
    }

    public func consoleEntries(on webView: WKWebView, level: String?, clear: Bool) async throws -> [ConsoleEntry] {
        let raw = try await runPageJS(
            webView,
            body: AgentScripts.readDebugScript,
            arguments: ["kind": "console", "clear": clear]
        )
        guard let obj = raw.objectValue, obj["available"]?.boolValue == true else {
            return []
        }
        let items = obj["entries"]?.arrayValue ?? []
        var entries: [ConsoleEntry] = []
        for item in items {
            let lvl = item["level"]?.stringValue ?? "log"
            if let level, level != "all", lvl != level { continue }
            entries.append(ConsoleEntry(
                ts: item["ts"]?.doubleValue ?? 0,
                level: lvl,
                text: item["text"]?.stringValue ?? ""
            ))
        }
        return entries
    }

    public func networkEntries(on webView: WKWebView, failedOnly: Bool, clear: Bool) async throws -> [NetworkEntry] {
        let raw = try await runPageJS(
            webView,
            body: AgentScripts.readDebugScript,
            arguments: ["kind": "network", "clear": clear]
        )
        guard let obj = raw.objectValue, obj["available"]?.boolValue == true else {
            return []
        }
        let items = obj["entries"]?.arrayValue ?? []
        var entries: [NetworkEntry] = []
        for item in items {
            let ok = item["ok"]?.boolValue ?? false
            if failedOnly && ok { continue }
            entries.append(NetworkEntry(
                ts: item["ts"]?.doubleValue ?? 0,
                kind: item["kind"]?.stringValue ?? "fetch",
                method: item["method"]?.stringValue ?? "GET",
                url: item["url"]?.stringValue ?? "",
                status: item["status"]?.intValue,
                ok: ok,
                durationMs: item["durationMs"]?.intValue ?? 0,
                error: item["error"]?.stringValue
            ))
        }
        return entries
    }

    // MARK: - Interactions

    public func click(on webView: WKWebView, target: String, button: String = "left",
                      clickCount: Int = 1, trusted: Bool = false) async throws -> JSONValue {
        let raw = try await runAgentJS(
            webView,
            body: AgentScripts.clickScript,
            arguments: [
                "target": target,
                "button": button,
                "clickCount": clickCount,
                "onlyLocate": trusted,
            ]
        )
        let dict = try requireOKObject(raw)
        if trusted {
            let x = dict["x"]?.doubleValue ?? 0
            let y = dict["y"]?.doubleValue ?? 0
            try await dispatchTrustedClick(on: webView, viewportX: x, viewportY: y, button: button, clickCount: clickCount)
        }
        return .object([
            "clicked": .bool(true),
            "tag": dict["tag"] ?? .string(""),
            "x": dict["x"] ?? .double(0),
            "y": dict["y"] ?? .double(0),
        ])
    }

    public func hover(on webView: WKWebView, target: String) async throws -> JSONValue {
        let raw = try await runAgentJS(webView, body: AgentScripts.hoverScript, arguments: ["target": target])
        let dict = try requireOKObject(raw)
        return .object([
            "hovered": .bool(true),
            "x": dict["x"] ?? .double(0),
            "y": dict["y"] ?? .double(0),
        ])
    }

    public func fill(on webView: WKWebView, target: String, value: String) async throws -> JSONValue {
        let raw = try await runAgentJS(
            webView,
            body: AgentScripts.fillScript,
            arguments: ["target": target, "value": value]
        )
        let dict = try requireOKObject(raw)
        return .object(["filled": .bool(true), "length": dict["valueLength"] ?? .int(value.count)])
    }

    public func typeText(on webView: WKWebView, text: String) async throws -> JSONValue {
        let raw = try await runAgentJS(webView, body: AgentScripts.typeScript, arguments: ["text": text])
        let dict = try requireOKObject(raw)
        return .object(["typed": dict["typed"] ?? .int(text.count)])
    }

    public func press(on webView: WKWebView, key: String) async throws -> JSONValue {
        let raw = try await runAgentJS(webView, body: AgentScripts.pressScript, arguments: ["keySpec": key])
        let dict = try requireOKObject(raw)
        return .object(["pressed": dict["key"] ?? .string(key)])
    }

    public func select(on webView: WKWebView, target: String, value: String) async throws -> JSONValue {
        let raw = try await runAgentJS(
            webView,
            body: AgentScripts.selectScript,
            arguments: ["target": target, "value": value]
        )
        let dict = try requireOKObject(raw)
        return .object([
            "selected": .bool(true),
            "value": dict["value"] ?? .string(value),
            "label": dict["label"] ?? .string(""),
        ])
    }

    public func check(on webView: WKWebView, target: String, checked: Bool) async throws -> JSONValue {
        let raw = try await runAgentJS(
            webView,
            body: AgentScripts.checkScript,
            arguments: ["target": target, "desired": checked]
        )
        let dict = try requireOKObject(raw)
        return .object(["checked": dict["checked"] ?? .bool(checked)])
    }

    public func scroll(on webView: WKWebView, direction: String?, target: String?, amount: Int?) async throws -> JSONValue {
        let raw = try await runAgentJS(
            webView,
            body: AgentScripts.scrollScript,
            arguments: [
                "direction": direction ?? NSNull(),
                "target": target ?? NSNull(),
                "amount": amount ?? NSNull(),
            ]
        )
        let dict = try requireOKObject(raw)
        return .object([
            "scrollX": dict["scrollX"] ?? .int(0),
            "scrollY": dict["scrollY"] ?? .int(0),
        ])
    }

    public func evaluate(on webView: WKWebView, expression: String, policy: AgentPolicy) async throws -> JSONValue {
        guard policy.allowEval else {
            throw AgentError.policyBlocked("JavaScript eval is disabled by session policy")
        }
        // Check syntax in Hop's isolated `hop-agent` world (unaffected by page CSP) BEFORE
        // executing anything in `.page`, so side-effecting code is guaranteed to run at most once.
        let isExpression = (try? await runAgentJS(
            webView,
            body: AgentScripts.parseExpressionCheckScript,
            arguments: ["expr": expression]
        ))?.boolValue ?? false

        if isExpression {
            return try await runPageJS(webView, body: "return (\n\(expression)\n)", arguments: [:])
        } else {
            return try await runPageJS(webView, body: expression, arguments: [:])
        }
    }

    public func documentTitle(on webView: WKWebView) async -> String {
        (try? await runAgentJS(webView, body: "return document.title || '';", arguments: [:]))?.stringValue ?? ""
    }

    // MARK: - Waiting

    public func wait(on webView: WKWebView, kind: String, value: String?, timeoutSeconds: TimeInterval) async throws -> JSONValue {
        let safeTimeout = timeoutSeconds.isFinite ? timeoutSeconds : 15.0
        let bounded = max(0.1, min(60.0, safeTimeout))
        if kind == "ms" {
            let ms = Int(value ?? "") ?? 500
            let clamped = max(0, min(30_000, ms))
            try await Task.sleep(for: .milliseconds(clamped))
            return .object(["waited": .bool(true), "ms": .int(clamped)])
        }

        let deadline = ContinuousClock.now + .milliseconds(Int(bounded * 1000))
        var idleSince: ContinuousClock.Instant?

        while ContinuousClock.now < deadline {
            switch kind {
            case "load":
                if !webView.isLoading {
                    let ready = (try? await runAgentJS(webView, body: AgentScripts.waitCheckScript, arguments: ["kind": "load", "value": ""]))?.boolValue ?? false
                    if ready { return .object(["waited": .bool(true), "kind": .string("load")]) }
                }

            case "idle":
                if !webView.isLoading {
                    let ready = (try? await runAgentJS(webView, body: AgentScripts.waitCheckScript, arguments: ["kind": "load", "value": ""]))?.boolValue ?? false
                    let inflight = (try? await runPageJS(webView, body: AgentScripts.readDebugScript, arguments: ["kind": "inflight", "clear": false]))?["inflight"]?.intValue ?? 0
                    if ready && inflight == 0 {
                        if let start = idleSince {
                            if start.duration(to: .now) >= .milliseconds(300) {
                                return .object(["waited": .bool(true), "kind": .string("idle")])
                            }
                        } else {
                            idleSince = .now
                        }
                    } else {
                        idleSince = nil
                    }
                } else {
                    idleSince = nil
                }

            case "selector", "text":
                guard let value, !value.isEmpty else {
                    throw AgentError.invalidParams("wait --\(kind) requires a value")
                }
                let matched = (try? await runAgentJS(webView, body: AgentScripts.waitCheckScript, arguments: ["kind": kind, "value": value]))?.boolValue ?? false
                if matched {
                    return .object(["waited": .bool(true), "kind": .string(kind), "value": .string(value)])
                }

            case "url":
                guard let value, !value.isEmpty else {
                    throw AgentError.invalidParams("wait --url requires a pattern")
                }
                let current = webView.url?.absoluteString ?? ""
                if Self.globMatches(current, pattern: value) {
                    return .object(["waited": .bool(true), "kind": .string("url"), "url": .string(current)])
                }

            default:
                throw AgentError.invalidParams("Unknown wait kind '\(kind)'")
            }

            try await Task.sleep(for: .milliseconds(50))
        }

        throw AgentError.timeout("Timed out after \(Int(bounded))s waiting for \(kind)\(value.map { " '\($0)'" } ?? "")")
    }

    // MARK: - Trusted NSEvent Dispatch

    private func dispatchTrustedClick(on webView: WKWebView, viewportX: Double, viewportY: Double,
                                      button: String, clickCount: Int) async throws {
        guard let window = webView.window else {
            throw AgentError.internalError("WebView has no window for trusted event dispatch")
        }
        let inView = NSPoint(x: viewportX, y: webView.isFlipped ? viewportY : webView.bounds.height - viewportY)
        let inWindow = webView.convert(inView, to: nil)
        let kinds: (NSEvent.EventType, NSEvent.EventType) = switch button {
        case "right": (.rightMouseDown, .rightMouseUp)
        case "middle": (.otherMouseDown, .otherMouseUp)
        default: (.leftMouseDown, .leftMouseUp)
        }
        let now = ProcessInfo.processInfo.systemUptime
        for n in 1...max(1, clickCount) {
            if let down = NSEvent.mouseEvent(with: kinds.0, location: inWindow, modifierFlags: [], timestamp: now,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                             clickCount: n, pressure: 1) {
                window.sendEvent(down)
            }
            try? await Task.sleep(for: .milliseconds(25))
            if let up = NSEvent.mouseEvent(with: kinds.1, location: inWindow, modifierFlags: [], timestamp: now + 0.025,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                           clickCount: n, pressure: 0) {
                window.sendEvent(up)
            }
        }
    }

    // MARK: - Private JS Execution Helpers

    private func formatJSError(_ error: Error) -> AgentError {
        let nsErr = error as NSError
        if let msg = nsErr.userInfo["WKJavaScriptExceptionMessage"] as? String, !msg.isEmpty {
            let line = nsErr.userInfo["WKJavaScriptExceptionLineNumber"] as? Int
            let col = nsErr.userInfo["WKJavaScriptExceptionColumnNumber"] as? Int
            switch (line, col) {
            case let (l?, c?): return .jsError("\(msg) (line \(l), col \(c))")
            case let (l?, nil): return .jsError("\(msg) (line \(l))")
            default: return .jsError(msg)
            }
        }
        return .jsError(error.localizedDescription)
    }

    private func runAgentJS(_ webView: WKWebView, body: String, arguments: [String: Any]) async throws -> JSONValue {
        do {
            let result = try await webView.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: Self.agentWorld)
            return JSONValue.fromBridge(result)
        } catch {
            throw formatJSError(error)
        }
    }

    private func runPageJS(_ webView: WKWebView, body: String, arguments: [String: Any]) async throws -> JSONValue {
        do {
            let result = try await webView.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: .page)
            return JSONValue.fromBridge(result)
        } catch {
            throw formatJSError(error)
        }
    }

    private func requireOKObject(_ value: JSONValue) throws -> [String: JSONValue] {
        guard let dict = value.objectValue else {
            throw AgentError.jsError("Unexpected script response")
        }
        if dict["ok"]?.boolValue == false {
            let code = dict["code"]?.stringValue ?? "js_error"
            let message = dict["message"]?.stringValue ?? "Script action failed"
            throw AgentError(code: code, message: message)
        }
        return dict
    }

    public nonisolated static func globMatches(_ text: String, pattern: String) -> Bool {
        if !pattern.contains("*") {
            return text.contains(pattern)
        }
        let escaped = NSRegularExpression.escapedPattern(for: pattern)
            .replacingOccurrences(of: "\\*", with: ".*")
        return text.range(of: "^\(escaped)$", options: .regularExpression) != nil
    }
}
