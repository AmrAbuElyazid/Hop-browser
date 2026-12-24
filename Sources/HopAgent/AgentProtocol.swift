import Foundation

/// Wire protocol version for HopAgent NDJSON RPC over Unix domain sockets.
public nonisolated let hopAgentProtocolVersion = 1

// MARK: - Dynamic JSON Value

/// Sendable JSON value used for flexible RPC params/results and JS evaluation output.
public nonisolated enum JSONValue: Equatable, Sendable, Codable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([JSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: JSONValue].self) {
            self = .object(obj)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let b): try container.encode(b)
        case .int(let i): try container.encode(i)
        case .double(let d):
            if d.isFinite {
                try container.encode(d)
            } else {
                try container.encodeNil()
            }
        case .string(let s): try container.encode(s)
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        }
    }

    /// Converts Foundation/WebKit bridge values (`NSNull`, `NSNumber`, `String`, `Array`, `Dictionary`).
    public static func fromBridge(_ value: Any?) -> JSONValue {
        guard let value else { return .null }
        if value is NSNull { return .null }
        if let s = value as? String { return .string(s) }
        if let n = value as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return .bool(n.boolValue)
            }
            let d = n.doubleValue
            if d.isFinite, let exact = Int(exactly: d) {
                return .int(exact)
            }
            return .double(d)
        }
        if let b = value as? Bool { return .bool(b) }
        if let i = value as? Int { return .int(i) }
        if let d = value as? Double { return .double(d) }
        if let arr = value as? [Any] { return .array(arr.map(fromBridge)) }
        if let dict = value as? [String: Any] {
            var out: [String: JSONValue] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict { out[k] = fromBridge(v) }
            return .object(out)
        }
        return .string(String(describing: value))
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let i): return i
        // Not one too large to be an Int, which `Int(d)` would stop the app at.
        case .double(let d): return Int(exactly: d)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    public subscript(_ key: String) -> JSONValue? {
        objectValue?[key]
    }

    public func prettyString() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self), let text = String(data: data, encoding: .utf8) else {
            return "null"
        }
        return text
    }

    public func compactString() -> String {
        switch self {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .int(let i): return String(i)
        case .double(let d): return String(d)
        case .string(let s): return s
        case .array, .object: return prettyString()
        }
    }
}

// MARK: - RPC Envelope

public nonisolated struct AgentError: Error, Codable, Equatable, Sendable {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public static func invalidParams(_ msg: String) -> AgentError { .init(code: "invalid_params", message: msg) }
    public static func notFound(_ msg: String) -> AgentError { .init(code: "not_found", message: msg) }
    public static func staleRef(_ msg: String) -> AgentError { .init(code: "stale_ref", message: msg) }
    public static func policyBlocked(_ msg: String) -> AgentError { .init(code: "policy_blocked", message: msg) }
    public static func timeout(_ msg: String) -> AgentError { .init(code: "timeout", message: msg) }
    public static func navigationFailed(_ msg: String) -> AgentError { .init(code: "navigation_failed", message: msg) }
    public static func jsError(_ msg: String) -> AgentError { .init(code: "js_error", message: msg) }
    public static func unauthorized(_ msg: String) -> AgentError { .init(code: "unauthorized", message: msg) }
    public static func denied(_ msg: String) -> AgentError { .init(code: "denied", message: msg) }
    public static func paused(_ msg: String) -> AgentError { .init(code: "paused", message: msg) }
    public static func readOnly(_ msg: String) -> AgentError { .init(code: "read_only", message: msg) }
    public static func internalError(_ msg: String) -> AgentError { .init(code: "internal_error", message: msg) }
}

public nonisolated struct AgentRequest: Codable, Equatable, Sendable {
    public let id: String
    public let method: String
    public let params: [String: JSONValue]?
    public let token: String?

    public init(id: String = UUID().uuidString, method: String, params: [String: JSONValue]? = nil, token: String? = nil) {
        self.id = id
        self.method = method
        self.params = params
        self.token = token
    }
}

public nonisolated struct AgentResponse: Codable, Equatable, Sendable {
    public let id: String
    public let ok: Bool
    public let result: JSONValue?
    public let error: AgentError?

    public init(id: String, ok: Bool, result: JSONValue? = nil, error: AgentError? = nil) {
        self.id = id
        self.ok = ok
        self.result = result
        self.error = error
    }

    public static func success(id: String, result: JSONValue) -> AgentResponse {
        AgentResponse(id: id, ok: true, result: result, error: nil)
    }

    public static func failure(id: String, error: AgentError) -> AgentResponse {
        AgentResponse(id: id, ok: false, result: nil, error: error)
    }
}

// MARK: - Domain DTOs

public nonisolated struct TabInfo: Codable, Equatable, Sendable {
    public let id: String
    public let url: String
    public let title: String
    public let active: Bool
    public let isLoading: Bool
    public let httpStatus: Int?
    public let spaceId: String?
    public let spaceName: String?

    public init(id: String, url: String, title: String, active: Bool, isLoading: Bool,
                httpStatus: Int? = nil, spaceId: String? = nil, spaceName: String? = nil) {
        self.id = id
        self.url = url
        self.title = title
        self.active = active
        self.isLoading = isLoading
        self.httpStatus = httpStatus
        self.spaceId = spaceId
        self.spaceName = spaceName
    }
}

/// Access scope granted to an agent attached to live Hop.app.
public nonisolated enum AgentLiveScope: String, Codable, CaseIterable, Identifiable, Equatable, Sendable {
    case agentSpace = "agent_space"
    case currentSpace = "current_space"
    case allSpaces = "all_spaces"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .agentSpace: "Agent Space"
        case .currentSpace: "Current Space"
        case .allSpaces: "All non-Private Spaces"
        }
    }

    public static func parseCLI(_ raw: String) -> AgentLiveScope? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "agent", "agent_space", "agentspace": return .agentSpace
        case "current", "current_space", "currentspace", "space": return .currentSpace
        case "all", "all_spaces", "allspaces": return .allSpaces
        default: return nil
        }
    }
}

public nonisolated struct SpaceInfo: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let tint: String
    public let active: Bool
    public let tabCount: Int

    public init(id: String, name: String, tint: String, active: Bool, tabCount: Int) {
        self.id = id
        self.name = name
        self.tint = tint
        self.active = active
        self.tabCount = tabCount
    }
}

public nonisolated struct LiveSessionInfo: Codable, Equatable, Sendable {
    public let sessionId: String
    public let clientName: String
    public let scope: AgentLiveScope
    public let spaceId: String?
    public let spaceName: String?
    public let readOnly: Bool
    public let allowEval: Bool
    public let debug: Bool
    public let paused: Bool
    public let createdAt: Double

    public init(sessionId: String, clientName: String, scope: AgentLiveScope, spaceId: String?,
                spaceName: String?, readOnly: Bool, allowEval: Bool, debug: Bool, paused: Bool, createdAt: Double) {
        self.sessionId = sessionId
        self.clientName = clientName
        self.scope = scope
        self.spaceId = spaceId
        self.spaceName = spaceName
        self.readOnly = readOnly
        self.allowEval = allowEval
        self.debug = debug
        self.paused = paused
        self.createdAt = createdAt
    }
}

public nonisolated struct ViewportSize: Codable, Equatable, Sendable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = max(200, min(4096, width))
        self.height = max(200, min(4096, height))
    }

    public static func parse(_ text: String) -> ViewportSize? {
        let parts = text.lowercased().split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]),
              w >= 200, w <= 4096, h >= 200, h <= 4096 else { return nil }
        return ViewportSize(width: w, height: h)
    }
}

public nonisolated struct SnapshotOptions: Codable, Equatable, Sendable {
    public var interactiveOnly: Bool
    public var compact: Bool
    public var selector: String?
    public var maxDepth: Int?
    public var maxChars: Int

    public init(interactiveOnly: Bool = false, compact: Bool = false, selector: String? = nil,
                maxDepth: Int? = nil, maxChars: Int = 40_000) {
        self.interactiveOnly = interactiveOnly
        self.compact = compact
        self.selector = selector
        self.maxDepth = maxDepth.map { max(0, min(64, $0)) }
        self.maxChars = max(500, min(250_000, maxChars))
    }
}

public nonisolated struct SnapshotResult: Codable, Equatable, Sendable {
    public let url: String
    public let title: String
    public let tree: String
    public let refsCount: Int
    public let truncated: Bool

    public init(url: String, title: String, tree: String, refsCount: Int, truncated: Bool) {
        self.url = url
        self.title = title
        self.tree = tree
        self.refsCount = refsCount
        self.truncated = truncated
    }
}

public nonisolated struct ConsoleEntry: Codable, Equatable, Sendable {
    public let ts: Double
    public let level: String
    public let text: String

    public init(ts: Double, level: String, text: String) {
        self.ts = ts
        self.level = level
        self.text = text
    }
}

public nonisolated struct NetworkEntry: Codable, Equatable, Sendable {
    public let ts: Double
    public let kind: String
    public let method: String
    public let url: String
    public let status: Int?
    public let ok: Bool
    public let durationMs: Int
    public let error: String?

    public init(ts: Double, kind: String, method: String, url: String, status: Int?, ok: Bool,
                durationMs: Int, error: String? = nil) {
        self.ts = ts
        self.kind = kind
        self.method = method
        self.url = url
        self.status = status
        self.ok = ok
        self.durationMs = durationMs
        self.error = error
    }
}

public nonisolated struct DialogEvent: Codable, Equatable, Sendable {
    public let ts: Double
    public let kind: String
    public let message: String
    public let defaultText: String?
    public let handled: String

    public init(ts: Double, kind: String, message: String, defaultText: String? = nil, handled: String) {
        self.ts = ts
        self.kind = kind
        self.message = message
        self.defaultText = defaultText
        self.handled = handled
    }
}

public nonisolated enum DialogAction: String, Codable, Equatable, Sendable {
    case accept
    case dismiss
}

public nonisolated struct DialogRule: Codable, Equatable, Sendable {
    public let action: DialogAction
    public let text: String?

    public init(action: DialogAction, text: String? = nil) {
        self.action = action
        self.text = text
    }
}

/// Experimental WebMCP (`navigator.modelContext` / `document.modelContext` / `<form toolname>`) tool descriptor.
public nonisolated struct WebMCPToolInfo: Codable, Equatable, Sendable {
    public let name: String
    public let description: String
    public let kind: String
    public let inputSchema: JSONValue
    public let autosubmit: Bool?

    public init(name: String, description: String, kind: String, inputSchema: JSONValue, autosubmit: Bool? = nil) {
        self.name = name
        self.description = description
        self.kind = kind
        self.inputSchema = inputSchema
        self.autosubmit = autosubmit
    }
}

// MARK: - Encoding Helpers

public nonisolated extension JSONValue {
    static func fromEncodable<T: Encodable>(_ value: T) throws -> JSONValue {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let data = try JSONEncoder().encode(self)
        return try JSONDecoder().decode(type, from: data)
    }
}
