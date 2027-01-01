import AppKit
import Foundation
import PDFKit
import WebKit

extension WKWebView {
    /// The page's main resource as it arrived: for a PDF, with whatever's
    /// been typed into its form. Whole only once it has finished loading.
    /// Outside WebKit's public interface, so asked for before use.
    public func mainResourceData() async -> Data? {
        let selector = NSSelectorFromString("_getMainResourceDataWithCompletionHandler:")
        guard responds(to: selector) else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector, @escaping @convention(block) (NSData?, NSError?) -> Void) -> Void
        let get = unsafeBitCast(method(for: selector), to: Getter.self)
        return await withCheckedContinuation { continuation in
            get(self, selector) { data, _ in continuation.resume(returning: data as Data?) }
        }
    }
}

/// A file an agent is uploading, until the file picker it's meant for opens.
public final class AgentUpload {
    private let file: URL
    fileprivate private(set) var isTaken = false
    fileprivate nonisolated let cancellation = AgentCancellation()

    public init(_ file: URL) { self.file = file }

    /// A tab has one upload at a time: a picker doesn't say which it's for.
    public static let isBusy = AgentError.invalidParams("Another upload to this tab is still waiting for its file picker")

    public var isWaiting: Bool { !isTaken && !cancellation.isCancelled }

    /// The file, for the first picker to ask. None once the upload is cancelled.
    public func take() -> URL? {
        guard isWaiting else { return nil }
        isTaken = true
        return file
    }
}

/// Drives any `WKWebView` (headless daemon or live Hop tab) using an isolated `WKContentWorld`.
public final class AgentPageDriver {
    public static let agentWorld = WKContentWorld.world(name: "hop-agent")

    private static var trustedMouseEventNumber = 1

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

    /// Builds the opt-in `.page`-world WebMCP (`navigator.modelContext` / `document.modelContext`) shim.
    /// Never registers any `WKScriptMessageHandler` in `.page` world.
    public static func makeWebMCPShimUserScript() -> WKUserScript {
        WKUserScript(
            source: AgentScripts.webMCPShimScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        )
    }

    /// Installs the opt-in `.page`-world WebMCP shim onto a `WKUserContentController`.
    public static func installWebMCPShim(on controller: WKUserContentController) {
        controller.addUserScript(makeWebMCPShimUserScript())
    }

    /// Disables and cleans up the `.page`-world WebMCP shim in the currently loaded document.
    public static func disableWebMCPShimNow(on webView: WKWebView) async {
        _ = try? await webView.callAsyncJavaScript(
            AgentScripts.disableWebMCPShimScript,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
    }

    /// Whether the currently loaded document's console and requests are kept.
    /// The debug observer and WebMCP shim are put there first if they're to be
    /// and aren't. Sent at once, ahead of anything asked of the page after this.
    public static func capture(_ on: Bool, on webView: WKWebView) {
        let scripts = (on ? [AgentScripts.debugObserverScript, AgentScripts.webMCPShimScript] : []) + [AgentScripts.recordDebugScript]
        webView.callAsyncJavaScript(scripts.joined(separator: "\n"), arguments: ["on": on], in: nil, in: .page) { _ in }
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

    // MARK: - Commands

    /// Runs a command that needs only a page, the same for a headless session
    /// and for a tab in Hop's windows. `page` gives the web view, and whether Hop
    /// knows it holds a PDF. It's asked once `params` has what the command needs,
    /// so a command that's refused wakes no tab.
    public func perform(_ method: String, params: [String: JSONValue], policy: AgentPolicy, check: (() throws -> Void)? = nil,
                        on page: () async throws -> (webView: WKWebView, isPDF: Bool)) async throws -> JSONValue {
        let target = params["target"]?.stringValue ?? ""
        let value = params["value"]?.stringValue
        let clear = params["clear"]?.boolValue ?? false
        switch method {
        case "snapshot":
            let options = SnapshotOptions(
                interactiveOnly: params["interactiveOnly"]?.boolValue ?? false,
                compact: params["compact"]?.boolValue ?? false,
                selector: params["selector"]?.stringValue,
                maxDepth: params["maxDepth"]?.intValue,
                maxChars: params["maxChars"]?.intValue ?? 40_000
            )
            let (webView, isPDF) = try await page()
            return try JSONValue.fromEncodable(try await snapshot(on: webView, options: options, isPDF: isPDF))

        case "text":
            let (webView, isPDF) = try await page()
            return try await text(
                on: webView,
                reader: params["reader"]?.boolValue ?? false,
                selector: params["selector"]?.stringValue,
                maxChars: params["maxChars"]?.intValue ?? 60_000,
                isPDF: isPDF
            )

        case "console":
            let entries = try await consoleEntries(on: page().webView, level: params["level"]?.stringValue, clear: clear)
            return .object(["entries": try JSONValue.fromEncodable(entries)])

        case "network":
            let failedOnly = params["failedOnly"]?.boolValue ?? false
            let entries = try await networkEntries(on: page().webView, failedOnly: failedOnly, clear: clear)
            return .object(["entries": try JSONValue.fromEncodable(entries)])

        case "hover":
            guard !target.isEmpty else { throw AgentError.invalidParams("hover requires 'target'") }
            return try await hover(on: page().webView, target: target)

        case "fill":
            guard !target.isEmpty, let value else {
                throw AgentError.invalidParams("fill requires 'target' and 'value'")
            }
            return try await fill(on: page().webView, target: target, value: value)

        case "type":
            guard let text = params["text"]?.stringValue else { throw AgentError.invalidParams("type requires 'text'") }
            return try await typeText(on: page().webView, text: text)

        case "select":
            guard !target.isEmpty, let value else {
                throw AgentError.invalidParams("select requires 'target' and 'value'")
            }
            return try await select(on: page().webView, target: target, value: value)

        case "check":
            guard !target.isEmpty else { throw AgentError.invalidParams("check requires 'target'") }
            return try await self.check(on: page().webView, target: target, checked: params["checked"]?.boolValue ?? true)

        case "scroll":
            let direction = params["direction"]?.stringValue
            guard !target.isEmpty || ["up", "down", "left", "right", "top", "bottom"].contains(direction) else {
                throw AgentError.invalidParams("scroll requires 'target', or 'direction' as up, down, left, right, top or bottom")
            }
            return try await scroll(
                on: page().webView,
                direction: direction,
                target: params["target"]?.stringValue,
                amount: params["amount"]?.intValue
            )

        case "eval":
            guard let expression = params["expression"]?.stringValue else {
                throw AgentError.invalidParams("eval requires 'expression'")
            }
            return .object(["value": try await evaluate(on: page().webView, expression: expression, policy: policy, check: check)])

        case "list_tools":
            return .object(["tools": try JSONValue.fromEncodable(try await listWebMCPTools(on: page().webView))])

        case "call_tool":
            guard let name = params["name"]?.stringValue, !name.isEmpty else {
                throw AgentError.invalidParams("call_tool requires 'name'")
            }
            return try await callWebMCPTool(
                on: page().webView,
                name: name,
                arguments: params["arguments"]?.objectValue ?? [:],
                timeoutSeconds: params["timeout"]?.doubleValue ?? 15.0,
                check: check
            )

        default:
            throw AgentError.notFound("Unknown method '\(method)'")
        }
    }

    // MARK: - Observation

    public func snapshot(on webView: WKWebView, options: SnapshotOptions, isPDF: Bool = false) async throws -> SnapshotResult {
        let raw = try await runAgentJS(
            webView,
            body: AgentScripts.snapshotScript,
            arguments: [
                "interactiveOnly": options.interactiveOnly,
                "compact": options.compact,
                "selector": options.selector ?? NSNull(),
                "maxDepth": options.maxDepth ?? NSNull(),
                "maxChars": options.maxChars,
            ]
        )
        let dict = try requireOKObject(raw)
        var tree = dict["tree"]?.stringValue ?? ""
        let detectedPDF = isPDF || dict["isPDF"]?.boolValue == true
        if detectedPDF && tree.isEmpty {
            tree = "(PDF document — use 'hop pdf text', 'hop pdf outline', or 'hop pdf fields' to inspect it)"
        }
        return SnapshotResult(
            url: dict["url"]?.stringValue ?? webView.url?.absoluteString ?? "",
            title: dict["title"]?.stringValue ?? webView.title ?? "",
            tree: tree,
            refsCount: dict["refsCount"]?.intValue ?? 0,
            truncated: dict["truncated"]?.boolValue ?? false
        )
    }

    public func text(on webView: WKWebView, reader: Bool, selector: String?, maxChars: Int = 60_000, isPDF: Bool = false) async throws -> JSONValue {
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
        var extracted = dict["text"]?.stringValue ?? ""
        var mode = dict["mode"]?.stringValue ?? "plain"
        let detectedPDF = isPDF || dict["isPDF"]?.boolValue == true
        if detectedPDF && extracted.isEmpty {
            mode = "pdf"
            extracted = "(PDF document — use 'hop pdf text', 'hop pdf outline', or 'hop pdf fields' to inspect it)"
        }
        return .object([
            "url": dict["url"] ?? .string(webView.url?.absoluteString ?? ""),
            "title": dict["title"] ?? .string(webView.title ?? ""),
            "mode": .string(mode),
            "text": .string(extracted),
            "truncated": dict["truncated"] ?? .bool(false),
        ])
    }

    /// `check` runs before anything is written; throwing leaves no file (the agent was paused meanwhile, say).
    public func screenshot(on webView: WKWebView, to outputURL: URL, fullPage: Bool, target: String?, allowOverwrite: Bool = true, retina: Bool = false,
                           check: (() throws -> Void)? = nil) async throws -> JSONValue {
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
        try check?()

        let bitmap: NSBitmapImageRep
        if !retina,
           let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
           image.size.width > 0, image.size.height > 0 {
            let targetW = max(1, Int(round(image.size.width)))
            let targetH = max(1, Int(round(image.size.height)))
            if cgImage.width > targetW || cgImage.height > targetH {
                let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
                let preferredSpace = cgImage.colorSpace ?? sRGB
                let ctx = CGContext(
                    data: nil,
                    width: targetW,
                    height: targetH,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: preferredSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) ?? CGContext(
                    data: nil,
                    width: targetW,
                    height: targetH,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: sRGB,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
                if let ctx {
                    ctx.interpolationQuality = .high
                    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
                    if let scaledCG = ctx.makeImage() {
                        bitmap = NSBitmapImageRep(cgImage: scaledCG)
                    } else {
                        bitmap = NSBitmapImageRep(cgImage: cgImage)
                    }
                } else {
                    bitmap = NSBitmapImageRep(cgImage: cgImage)
                }
            } else {
                bitmap = NSBitmapImageRep(cgImage: cgImage)
            }
        } else if let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
            bitmap = rep
        } else {
            throw AgentError.internalError("Failed to encode screenshot as PNG")
        }

        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw AgentError.internalError("Failed to encode screenshot as PNG")
        }

        let parent = outputURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        do {
            try png.write(to: outputURL, options: allowOverwrite ? .atomic : .withoutOverwriting)
        } catch let err as NSError where !allowOverwrite && err.domain == NSCocoaErrorDomain && err.code == NSFileWriteFileExistsError {
            throw AgentError.policyBlocked("Refusing to overwrite existing file: \(outputURL.path)")
        }
        return .object([
            "path": .string(outputURL.path),
            "bytes": .int(png.count),
            "width": .int(bitmap.pixelsWide),
            "height": .int(bitmap.pixelsHigh),
        ])
    }

    /// The PDF that arrived, when the page is one: a picture of the page holds
    /// only what's on screen. nil for any other page, and for reading a PDF
    /// that wants a password, where what's on screen says so.
    private func pdfFile(on webView: WKWebView, toSave: Bool) async throws -> Data? {
        guard try await runAgentJS(webView, body: "return document.contentType;", arguments: [:]).stringValue == "application/pdf" else { return nil }
        guard !webView.isLoading else {
            throw AgentError.invalidParams("The PDF is still loading; wait for it to finish and try again")
        }
        guard let file = await webView.mainResourceData() else {
            throw AgentError.internalError("Unable to get the PDF from the page")
        }
        return !toSave && PDFDocument(data: file)?.isLocked == true ? nil : file
    }

    /// `check`: as for a screenshot.
    public func pdf(on webView: WKWebView, mode: String, outputURL: URL? = nil, cachedPDFData: Data? = nil, allowOverwrite: Bool = true,
                    check: (() throws -> Void)? = nil) async throws -> JSONValue {
        let data: Data
        if let cachedPDFData {
            data = cachedPDFData
        } else if let file = try await pdfFile(on: webView, toSave: mode == "save") {
            data = file
        } else {
            do {
                data = try await webView.pdf()
            } catch {
                throw AgentError.internalError("Failed to render PDF from page: \(error.localizedDescription)")
            }
        }

        try check?()
        if mode == "save" {
            guard let outputURL else {
                throw AgentError.invalidParams("pdf save requires an output file path")
            }
            try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                try data.write(to: outputURL, options: allowOverwrite ? .atomic : .withoutOverwriting)
            } catch let err as NSError where !allowOverwrite && err.domain == NSCocoaErrorDomain && err.code == NSFileWriteFileExistsError {
                throw AgentError.policyBlocked("Refusing to overwrite existing file: \(outputURL.path)")
            }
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

    /// `check` runs before each trusted press; throwing ends the click with
    /// that error (the agent was stopped or paused meanwhile, say).
    /// Clicks `target` and waits for the picker it opens to take the file.
    /// false when none did within `limit`.
    public func upload(_ upload: AgentUpload, to target: String, on webView: WKWebView, limit: Duration,
                       while isAllowed: () -> Bool = { true }) async throws -> Bool {
        try await withTaskCancellationHandler {
            _ = try await click(on: webView, target: target)
            let deadline = ContinuousClock.now + limit
            while upload.isWaiting, isAllowed(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            return upload.isTaken
        } onCancel: {
            upload.cancellation.cancel()
        }
    }

    public func click(on webView: WKWebView, target: String, button: String = "left",
                      clickCount: Int = 1, trusted: Bool = false, check: (() throws -> Void)? = nil) async throws -> JSONValue {
        // A triple click is the most a page has a use for.
        guard (1...3).contains(clickCount) else {
            throw AgentError.invalidParams("clickCount must be 1, 2 or 3")
        }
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
            try await dispatchTrustedClick(on: webView, viewportX: x, viewportY: y, button: button, clickCount: clickCount, check: check)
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

    public func press(on webView: WKWebView, key: String, trusted: Bool = false, allowCommandShortcuts: Bool = true) async throws -> JSONValue {
        if trusted {
            let normalized = try await dispatchTrustedKey(on: webView, keySpec: key, allowCommandShortcuts: allowCommandShortcuts)
            return .object(["pressed": .string(normalized), "trusted": .bool(true)])
        }
        let raw = try await runAgentJS(webView, body: AgentScripts.pressScript, arguments: ["keySpec": key])
        let dict = try requireOKObject(raw)
        return .object(["pressed": dict["key"] ?? .string(key), "trusted": .bool(false)])
    }

    // MARK: - Experimental WebMCP

    private static let maxWebMCPToolSchemaBytes = 16 * 1024
    private static let maxWebMCPTotalSchemaBytes = 256 * 1024
    private static let maxWebMCPResultBytes = 64 * 1024

    /// Lists both imperative (`navigator.modelContext` / `document.modelContext`) and declarative
    /// (`<form toolname="...">`) WebMCP tools on the current page.
    public func listWebMCPTools(on webView: WKWebView, timeoutSeconds: TimeInterval = 3.0) async throws -> [WebMCPToolInfo] {
        var result: [WebMCPToolInfo] = []
        var seen = Set<String>()
        var totalSchemaBytes = 0
        let encoder = JSONEncoder()
        let boundedTimeout = timeoutSeconds.isFinite ? max(0.5, min(15.0, timeoutSeconds)) : 3.0

        func appendTools(_ items: [JSONValue], defaultKind: String) {
            for item in items {
                guard result.count < 100 else { break }
                guard let name = item["name"]?.stringValue, !name.isEmpty, seen.insert(name).inserted else { continue }
                let rawSchema = item["inputSchema"] ?? .object(["type": .string("object"), "properties": .object([:])])
                let schemaBytes = (try? encoder.encode(rawSchema).count) ?? 0
                let safeSchema: JSONValue
                let countedBytes: Int
                if schemaBytes > Self.maxWebMCPToolSchemaBytes {
                    safeSchema = .object(["type": .string("object"), "properties": .object([:])])
                    countedBytes = 33
                } else {
                    safeSchema = rawSchema
                    countedBytes = schemaBytes
                }
                guard totalSchemaBytes + countedBytes <= Self.maxWebMCPTotalSchemaBytes else { break }
                totalSchemaBytes += countedBytes
                result.append(WebMCPToolInfo(
                    name: name,
                    description: item["description"]?.stringValue ?? "",
                    kind: item["kind"]?.stringValue ?? defaultKind,
                    inputSchema: safeSchema,
                    autosubmit: item["autosubmit"]?.boolValue
                ))
            }
        }

        if let imperative = (try? await runPageJSWithTimeout(
            webView,
            body: AgentScripts.listImperativeWebMCPToolsScript,
            arguments: [:],
            timeoutSeconds: boundedTimeout
        ))?.arrayValue {
            appendTools(imperative, defaultKind: "imperative")
        }

        if let declarative = (try? await runAgentJS(webView, body: AgentScripts.listDeclarativeWebMCPToolsScript, arguments: [:]))?.arrayValue {
            appendTools(declarative, defaultKind: "declarative")
        }
        return result
    }

    /// Invokes an imperative or declarative WebMCP tool on the page with a JSON object of arguments.
    public func callWebMCPTool(
        on webView: WKWebView,
        name: String,
        arguments: [String: JSONValue],
        timeoutSeconds: TimeInterval = 15.0,
        check: (() throws -> Void)? = nil
    ) async throws -> JSONValue {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AgentError.invalidParams("WebMCP tool name is empty")
        }
        let boundedTimeout = timeoutSeconds.isFinite ? max(0.5, min(300.0, timeoutSeconds)) : 15.0
        let bridgeArgs = toBridgeObject(arguments)

        // Try imperative tool registry first (with hard timeout race so a hanging page Promise
        // never stalls the main actor or server); fall back to declarative `<form toolname="...">`.
        let impRaw = try await runPageJSWithTimeout(
            webView,
            body: AgentScripts.callImperativeWebMCPToolScript,
            arguments: [
                "toolName": trimmed,
                "toolArgs": bridgeArgs,
                "timeoutMs": Int(boundedTimeout * 1000),
            ],
            timeoutSeconds: boundedTimeout + 0.5
        )
        if let dict = impRaw.objectValue, dict["ok"]?.boolValue == true {
            let safeResult = Self.capWebMCPResult(dict["result"] ?? .null)
            return .object([
                "tool": .string(trimmed),
                "kind": .string("imperative"),
                "result": safeResult,
            ])
        }
        if let dict = impRaw.objectValue, dict["code"]?.stringValue != "not_found" {
            throw AgentError(
                code: dict["code"]?.stringValue ?? "js_error",
                message: dict["message"]?.stringValue ?? "WebMCP tool failed"
            )
        }

        // Filling in the form instead: not if the agent was paused meanwhile, say.
        try check?()
        let declRaw = try await runAgentJS(
            webView,
            body: AgentScripts.callDeclarativeWebMCPToolScript,
            arguments: ["toolName": trimmed, "toolArgs": bridgeArgs]
        )
        let declDict = try requireOKObject(declRaw)
        return .object([
            "tool": .string(trimmed),
            "kind": .string("declarative"),
            "result": Self.capWebMCPResult(declDict["result"] ?? .null),
        ])
    }

    private static func capWebMCPResult(_ value: JSONValue) -> JSONValue {
        guard let encoded = try? JSONEncoder().encode(value), encoded.count > maxWebMCPResultBytes else {
            return value
        }
        let prefix = String(decoding: encoded.prefix(maxWebMCPResultBytes), as: UTF8.self)
        return .string(prefix + "… [truncated]")
    }

    private func toBridgeObject(_ dict: [String: JSONValue]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (k, v) in dict { out[k] = toBridgeValue(v) }
        return out
    }

    private func toBridgeValue(_ value: JSONValue) -> Any {
        switch value {
        case .null: return NSNull()
        case .bool(let b): return b
        case .int(let i): return i
        case .double(let d): return d
        case .string(let s): return s
        case .array(let arr): return arr.map(toBridgeValue)
        case .object(let obj): return toBridgeObject(obj)
        }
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

    /// `check` runs before the page's own world is touched; throwing leaves it be (the agent was paused meanwhile, say).
    public func evaluate(on webView: WKWebView, expression: String, policy: AgentPolicy, check: (() throws -> Void)? = nil) async throws -> JSONValue {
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

        try check?()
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

    /// `check` runs before each look at the page; throwing ends the wait with
    /// that error (a live tab now on a blocked domain, say). `countsRequests`:
    /// the page has Hop's debug observer, which counts its requests under way
    /// for "idle". Without it, nothing is asked in the page's own world, where
    /// the page could answer instead, and see that an agent waits.
    public func wait(on webView: WKWebView, kind: String, value: String?, timeoutSeconds: TimeInterval,
                     countsRequests: Bool, check: (() throws -> Void)? = nil) async throws -> JSONValue {
        let safeTimeout = timeoutSeconds.isFinite ? timeoutSeconds : 15.0
        let bounded = max(0.1, min(60.0, safeTimeout))
        if kind == "ms" {
            let ms = Int(value ?? "") ?? 500
            let clamped = max(0, min(30_000, ms))
            let end = ContinuousClock.now + .milliseconds(clamped)
            while ContinuousClock.now < end {
                try check?()
                try await Task.sleep(for: min(.milliseconds(50), end - .now))
            }
            return .object(["waited": .bool(true), "ms": .int(clamped)])
        }

        let deadline = ContinuousClock.now + .milliseconds(Int(bounded * 1000))
        var idleSince: ContinuousClock.Instant?

        while ContinuousClock.now < deadline {
            try check?()
            switch kind {
            case "load":
                if !webView.isLoading {
                    let ready = (try? await runAgentJS(webView, body: AgentScripts.waitCheckScript, arguments: ["kind": "load", "value": ""]))?.boolValue ?? false
                    if ready { return .object(["waited": .bool(true), "kind": .string("load")]) }
                }

            case "idle":
                if !webView.isLoading {
                    let ready = (try? await runAgentJS(webView, body: AgentScripts.waitCheckScript, arguments: ["kind": "load", "value": ""]))?.boolValue ?? false
                    let inflight = !countsRequests ? 0 : (try? await runPageJS(webView, body: AgentScripts.readDebugScript, arguments: ["kind": "inflight", "clear": false]))?["inflight"]?.intValue ?? 0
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
                    // Confirm the committed document's own `location.href` matches `webView.url`
                    // and has parsed past `loading`, without stalling on slow images/subresources.
                    if let docState = (try? await runAgentJS(
                        webView,
                        body: "return { href: location.href || '', ready: document.readyState || '' };",
                        arguments: [:]
                    ))?.objectValue {
                        let href = docState["href"]?.stringValue ?? ""
                        let ready = docState["ready"]?.stringValue ?? ""
                        if !href.isEmpty, href == current, Self.globMatches(href, pattern: value), ready != "loading" {
                            return .object(["waited": .bool(true), "kind": .string("url"), "url": .string(href)])
                        }
                    } else if !webView.isLoading {
                        // Fallback for non-scriptable documents where JS evaluation cannot run.
                        return .object(["waited": .bool(true), "kind": .string("url"), "url": .string(current)])
                    }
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
                                      button: String, clickCount: Int, check: (() throws -> Void)?) async throws {
        guard button == "left" else {
            throw AgentError.policyBlocked("Trusted clicks only support the primary (left) mouse button to prevent opening native context menus (omit --trusted for synthetic right/middle click)")
        }
        guard let window = webView.window, !webView.isHiddenOrHasHiddenAncestor, webView.alphaValue > 0.01 else {
            throw AgentError.policyBlocked("Trusted click requires a visible WebView attached to a window (reveal the tab first with 'hop show', or omit --trusted)")
        }
        // CSS viewport coordinates scale by pageZoom * magnification into WKWebView view points.
        let scale = Double(webView.pageZoom * webView.magnification)
        let scaledX = viewportX * scale
        let scaledY = viewportY * scale
        let inView = NSPoint(x: scaledX, y: webView.isFlipped ? scaledY : webView.bounds.height - scaledY)
        guard webView.bounds.contains(inView) else {
            throw AgentError.policyBlocked("Target point is outside the visible WebView bounds (scroll into view or omit --trusted)")
        }
        let inWindow = webView.convert(inView, to: nil)
        let hitPoint = window.contentView?.superview?.convert(inWindow, from: nil) ?? inWindow
        // Verify that the target window point actually hits this WebView (and not a hidden tab,
        // another split pane, sidebar, takeover banner, or notice card sitting on top of it).
        guard let hit = window.contentView?.hitTest(hitPoint),
              hit === webView || hit.isDescendant(of: webView) else {
            throw AgentError.policyBlocked("Target point is covered or not visible in Hop's window (reveal the tab first with 'hop show', or omit --trusted)")
        }
        // Dispatch directly to the hit WebView rather than `window.sendEvent`: AppKit drops
        // mouseDown sent through `window.sendEvent` when the app/window isn't active (always true
        // in headless mode and in live mode while Terminal/agent UI has focus), and direct dispatch
        // guarantees the event can never land on Hop chrome.
        let now = ProcessInfo.processInfo.systemUptime
        for n in 1...clickCount {
            try check?()
            let downNum = Self.trustedMouseEventNumber
            Self.trustedMouseEventNumber &+= 1
            let upNum = Self.trustedMouseEventNumber
            Self.trustedMouseEventNumber &+= 1
            if let down = NSEvent.mouseEvent(with: .leftMouseDown, location: inWindow, modifierFlags: [], timestamp: now,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: downNum,
                                             clickCount: n, pressure: 1) {
                hit.mouseDown(with: down)
            }
            try? await Task.sleep(for: .milliseconds(25))
            if let up = NSEvent.mouseEvent(with: .leftMouseUp, location: inWindow, modifierFlags: [], timestamp: now + 0.025,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: upNum,
                                           clickCount: n, pressure: 0) {
                hit.mouseUp(with: up)
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    private struct USKeyEntry {
        let keyCode: UInt16
        let unshifted: String
        let shifted: String
        let impliedShift: Bool
    }

    private static func parseTrustedKeySpec(_ keySpec: String) throws -> (flags: NSEvent.ModifierFlags, mainKey: String) {
        var remaining = keySpec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remaining.isEmpty else {
            throw AgentError.invalidParams("Key specification is empty")
        }
        var flags: NSEvent.ModifierFlags = []
        while remaining != "+" {
            guard let plusIdx = remaining.firstIndex(of: "+") else { break }
            let mod = remaining[..<plusIdx].trimmingCharacters(in: .whitespacesAndNewlines)
            let rest = remaining[remaining.index(after: plusIdx)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rest.isEmpty else {
                throw AgentError.invalidParams("Invalid key specification '\(keySpec)' (missing key after '+')")
            }
            switch mod.lowercased() {
            case "cmd", "meta", "command": flags.insert(.command)
            case "ctrl", "control": flags.insert(.control)
            case "alt", "opt", "option": flags.insert(.option)
            case "shift": flags.insert(.shift)
            default:
                throw AgentError.invalidParams("Unknown modifier '\(mod)' in key '\(keySpec)'")
            }
            remaining = rest
        }
        return (flags, remaining)
    }

    private func dispatchTrustedKey(on webView: WKWebView, keySpec: String, allowCommandShortcuts: Bool) async throws -> String {
        guard let window = webView.window else {
            throw AgentError.policyBlocked("Trusted key events require a tab attached to a window (select or reveal the tab first, or omit --trusted)")
        }

        let parsed = try Self.parseTrustedKeySpec(keySpec)
        var flags = parsed.flags
        let rawMain = parsed.mainKey

        if !allowCommandShortcuts && !flags.isDisjoint(with: [.command, .control, .option]) {
            throw AgentError.policyBlocked("Trusted key chords with Cmd/Ctrl/Option are blocked in live Hop mode to prevent triggering browser menu shortcuts (omit --trusted to send synthetic DOM KeyboardEvents)")
        }

        let (keyCode, chars, charsNoMod, normalized): (UInt16, String, String, String)
        switch rawMain.lowercased() {
        case "enter", "return":
            (keyCode, chars, charsNoMod, normalized) = (36, "\r", "\r", "Enter")
        case "tab":
            let ch = flags.contains(.shift) ? "\u{19}" : "\t"
            (keyCode, chars, charsNoMod, normalized) = (48, ch, "\t", "Tab")
        case "esc", "escape":
            (keyCode, chars, charsNoMod, normalized) = (53, "\u{1b}", "\u{1b}", "Escape")
        case "space", " ":
            (keyCode, chars, charsNoMod, normalized) = (49, " ", " ", "Space")
        case "backspace":
            (keyCode, chars, charsNoMod, normalized) = (51, "\u{7f}", "\u{7f}", "Backspace")
        case "delete":
            let ch = String(UnicodeScalar(NSDeleteFunctionKey)!)
            (keyCode, chars, charsNoMod, normalized) = (117, ch, ch, "Delete")
        case "up", "arrowup":
            let ch = String(UnicodeScalar(NSUpArrowFunctionKey)!)
            flags.insert(.function)
            (keyCode, chars, charsNoMod, normalized) = (126, ch, ch, "ArrowUp")
        case "down", "arrowdown":
            let ch = String(UnicodeScalar(NSDownArrowFunctionKey)!)
            flags.insert(.function)
            (keyCode, chars, charsNoMod, normalized) = (125, ch, ch, "ArrowDown")
        case "left", "arrowleft":
            let ch = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
            flags.insert(.function)
            (keyCode, chars, charsNoMod, normalized) = (123, ch, ch, "ArrowLeft")
        case "right", "arrowright":
            let ch = String(UnicodeScalar(NSRightArrowFunctionKey)!)
            flags.insert(.function)
            (keyCode, chars, charsNoMod, normalized) = (124, ch, ch, "ArrowRight")
        case "home":
            let ch = String(UnicodeScalar(NSHomeFunctionKey)!)
            flags.insert(.function)
            (keyCode, chars, charsNoMod, normalized) = (115, ch, ch, "Home")
        case "end":
            let ch = String(UnicodeScalar(NSEndFunctionKey)!)
            flags.insert(.function)
            (keyCode, chars, charsNoMod, normalized) = (119, ch, ch, "End")
        case "pageup":
            let ch = String(UnicodeScalar(NSPageUpFunctionKey)!)
            flags.insert(.function)
            (keyCode, chars, charsNoMod, normalized) = (116, ch, ch, "PageUp")
        case "pagedown":
            let ch = String(UnicodeScalar(NSPageDownFunctionKey)!)
            flags.insert(.function)
            (keyCode, chars, charsNoMod, normalized) = (121, ch, ch, "PageDown")
        default:
            guard rawMain.count == 1, let entry = Self.usKeyEntry(for: rawMain) else {
                throw AgentError.invalidParams("Unsupported trusted key '\(rawMain)' (use 'type' or synthetic 'press' for non-ASCII or unmapped keys)")
            }
            if entry.impliedShift {
                flags.insert(.shift)
            }
            let outChar = flags.contains(.shift) ? entry.shifted : entry.unshifted
            (keyCode, chars, charsNoMod, normalized) = (entry.keyCode, outChar, entry.unshifted, outChar)
        }

        let windowNumber = window.windowNumber
        let now = ProcessInfo.processInfo.systemUptime
        guard let down = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: flags,
            timestamp: now,
            windowNumber: windowNumber,
            context: nil,
            characters: chars,
            charactersIgnoringModifiers: charsNoMod,
            isARepeat: false,
            keyCode: keyCode
        ),
        let up = NSEvent.keyEvent(
            with: .keyUp,
            location: .zero,
            modifierFlags: flags,
            timestamp: now + 0.02,
            windowNumber: windowNumber,
            context: nil,
            characters: chars,
            charactersIgnoringModifiers: charsNoMod,
            isARepeat: false,
            keyCode: keyCode
        ) else {
            throw AgentError.internalError("Failed to synthesize native NSEvent for key '\(keySpec)'")
        }

        webView.keyDown(with: down)
        try? await Task.sleep(for: .milliseconds(25))
        webView.keyUp(with: up)
        try? await Task.sleep(for: .milliseconds(25))
        return normalized
    }

    private static func usKeyEntry(for key: String) -> USKeyEntry? {
        let baseKeys: [(code: UInt16, unshifted: String, shifted: String)] = [
            (0, "a", "A"), (1, "s", "S"), (2, "d", "D"), (3, "f", "F"), (4, "h", "H"),
            (5, "g", "G"), (6, "z", "Z"), (7, "x", "X"), (8, "c", "C"), (9, "v", "V"),
            (11, "b", "B"), (12, "q", "Q"), (13, "w", "W"), (14, "e", "E"), (15, "r", "R"),
            (16, "y", "Y"), (17, "t", "T"), (18, "1", "!"), (19, "2", "@"), (20, "3", "#"),
            (21, "4", "$"), (22, "6", "^"), (23, "5", "%"), (24, "=", "+"), (25, "9", "("),
            (26, "7", "&"), (27, "-", "_"), (28, "8", "*"), (29, "0", ")"), (30, "]", "}"),
            (31, "o", "O"), (32, "u", "U"), (33, "[", "{"), (34, "i", "I"), (35, "p", "P"),
            (37, "l", "L"), (38, "j", "J"), (39, "'", "\""), (40, "k", "K"), (41, ";", ":"),
            (42, "\\", "|"), (43, ",", "<"), (44, "/", "?"), (45, "n", "N"), (46, "m", "M"),
            (47, ".", ">"), (50, "`", "~"),
        ]
        for entry in baseKeys {
            if key == entry.unshifted {
                return USKeyEntry(keyCode: entry.code, unshifted: entry.unshifted, shifted: entry.shifted, impliedShift: false)
            }
            if key == entry.shifted {
                return USKeyEntry(keyCode: entry.code, unshifted: entry.unshifted, shifted: entry.shifted, impliedShift: true)
            }
        }
        return nil
    }

    // MARK: - Private JS Execution Helpers

    private func formatJSError(_ error: Error) -> AgentError {
        let nsErr = error as NSError
        if let msg = nsErr.userInfo["WKJavaScriptExceptionMessage"] as? String, !msg.isEmpty {
            let line = nsErr.userInfo["WKJavaScriptExceptionLineNumber"] as? Int
            let col = nsErr.userInfo["WKJavaScriptExceptionColumnNumber"] as? Int
            if let l = line, l > 0 {
                if let c = col, c > 0 {
                    return .jsError("\(msg) (line \(l), col \(c))")
                }
                return .jsError("\(msg) (line \(l))")
            }
            return .jsError(msg)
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

    /// Runs a `.page`-world async JS snippet with an independent Swift-side deadline so a
    /// page-defined unsettled Promise or hostile override can never stall the main actor indefinitely.
    private func runPageJSWithTimeout(
        _ webView: WKWebView,
        body: String,
        arguments: [String: Any],
        timeoutSeconds: TimeInterval
    ) async throws -> JSONValue {
        let ms = max(100, Int(timeoutSeconds * 1000))
        final class ResumeGate: @unchecked Sendable {
            var resumed = false
            var timeoutTask: Task<Void, Never>?
            var finish: (@MainActor (Result<JSONValue, Error>) -> Void)?
        }
        let gate = ResumeGate()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<JSONValue, Error>) in
                let finish: @MainActor (Result<JSONValue, Error>) -> Void = { result in
                    guard !gate.resumed else { return }
                    gate.resumed = true
                    gate.timeoutTask?.cancel()
                    gate.timeoutTask = nil
                    gate.finish = nil
                    continuation.resume(with: result)
                }
                gate.finish = finish
                gate.timeoutTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(ms))
                    finish(.failure(AgentError.timeout("Page WebMCP script timed out after \(String(format: "%.1f", timeoutSeconds))s")))
                }
                Task { @MainActor in
                    do {
                        let raw = try await webView.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: .page)
                        finish(.success(JSONValue.fromBridge(raw)))
                    } catch {
                        finish(.failure(self.formatJSError(error)))
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in
                gate.finish?(.failure(AgentError.timeout("Page WebMCP script was cancelled")))
            }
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

    /// The cookies a page on `host` is sent: its own, and those with a dot,
    /// which are for a site and everything under it.
    public nonisolated static func cookies(_ all: [HTTPCookie], for host: String?) -> [HTTPCookie] {
        guard let host, !host.isEmpty else { return [] }
        return all.filter { cookie in
            let domain = cookie.domain.lowercased()
            return domain.hasPrefix(".") ? ("." + host).hasSuffix(domain) : host == domain
        }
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
