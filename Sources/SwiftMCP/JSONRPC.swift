import Foundation

/// JSON-RPC 2.0 ID representation (Int, String, or Null)
public enum JSONRPCID: Codable, Hashable, Sendable {
    case string(String)
    case int(Int)
    case null

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let intVal = try? container.decode(Int.self) {
            self = .int(intVal)
        } else if let strVal = try? container.decode(String.self) {
            self = .string(strVal)
        } else {
            self = .null
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s):
            try container.encode(s)
        case .int(let i):
            try container.encode(i)
        case .null:
            try container.encodeNil()
        }
    }
}

/// A dynamic Codable container representing any valid JSON structure
public enum AnyCodable: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([AnyCodable])
    case dictionary([String: AnyCodable])

    public init(from decoder: any Decoder) throws {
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
        } else if let a = try? container.decode([AnyCodable].self) {
            self = .array(a)
        } else if let d = try? container.decode([String: AnyCodable].self) {
            self = .dictionary(d)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported value type")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let b):
            try container.encode(b)
        case .int(let i):
            try container.encode(i)
        case .double(let d):
            try container.encode(d)
        case .string(let s):
            try container.encode(s)
        case .array(let a):
            try container.encode(a)
        case .dictionary(let d):
            try container.encode(d)
        }
    }
    
    public init(_ val: Any?) {
        guard let val = val else {
            self = .null
            return
        }
        if let b = val as? Bool {
            self = .bool(b)
        } else if let i = val as? Int {
            self = .int(i)
        } else if let d = val as? Double {
            self = .double(d)
        } else if let s = val as? String {
            self = .string(s)
        } else if let a = val as? [Any] {
            self = .array(a.map { AnyCodable($0) })
        } else if let d = val as? [String: Any] {
            self = .dictionary(d.mapValues { AnyCodable($0) })
        } else {
            self = .null
        }
    }
    
    public var value: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .int(let i): return i
        case .double(let d): return d
        case .string(let s): return s
        case .array(let a): return a.map { $0.value }
        case .dictionary(let d): return d.mapValues { $0.value }
        }
    }
}

/// JSON-RPC 2.0 Request structure
public struct JSONRPCRequest: Codable, Sendable {
    public let jsonrpc: String = "2.0"
    public let id: JSONRPCID
    public let method: String
    public let params: [String: AnyCodable]?

    public init(id: JSONRPCID, method: String, params: [String: AnyCodable]?) {
        self.id = id
        self.method = method
        self.params = params
    }
}

/// JSON-RPC 2.0 Notification structure (no id)
public struct JSONRPCNotification: Codable, Sendable {
    public let jsonrpc: String = "2.0"
    public let method: String
    public let params: [String: AnyCodable]?

    public init(method: String, params: [String: AnyCodable]?) {
        self.method = method
        self.params = params
    }
}

/// JSON-RPC 2.0 Error structure
public struct JSONRPCError: Codable, Error, Sendable, CustomStringConvertible {
    public let code: Int
    public let message: String
    public let data: AnyCodable?

    public init(code: Int, message: String, data: AnyCodable? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }
    
    public var description: String {
        return "JSON-RPC Error [\(code)]: \(message)"
    }
}

/// JSON-RPC 2.0 Response structure
public struct JSONRPCResponse: Codable, Sendable {
    public let jsonrpc: String = "2.0"
    public let id: JSONRPCID
    public let result: AnyCodable?
    public let error: JSONRPCError?

    public init(id: JSONRPCID, result: AnyCodable?, error: JSONRPCError?) {
        self.id = id
        self.result = result
        self.error = error
    }
}

/// Multi-purpose JSON-RPC 2.0 message parser
public enum JSONRPCMessage: Decodable, Sendable {
    case request(JSONRPCRequest)
    case response(JSONRPCResponse)
    case notification(JSONRPCNotification)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let jsonrpc = try container.decode(String.self, forKey: .jsonrpc)
        guard jsonrpc == "2.0" else {
            throw DecodingError.dataCorruptedError(forKey: .jsonrpc, in: container, debugDescription: "Invalid JSON-RPC version")
        }

        if container.contains(.id) {
            if container.contains(.method) {
                let req = try JSONRPCRequest(from: decoder)
                self = .request(req)
            } else {
                let resp = try JSONRPCResponse(from: decoder)
                self = .response(resp)
            }
        } else {
            let notif = try JSONRPCNotification(from: decoder)
            self = .notification(notif)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case jsonrpc, id, method
    }
}

/// Errors raised during MCP communication
public enum MCPError: Error, CustomStringConvertible, Sendable {
    case processNotRunning
    case connectionFailed(String)
    case requestFailed(Int, String, AnyCodable?)
    case toolNotFound(String)
    case invalidResponse(String)
    case timeout(String)

    public var description: String {
        switch self {
        case .processNotRunning:
            return "MCP Subprocess is not running"
        case .connectionFailed(let msg):
            return "MCP connection failed: \(msg)"
        case .requestFailed(let code, let msg, _):
            return "MCP request failed [\(code)]: \(msg)"
        case .toolNotFound(let name):
            return "MCP tool not found: \(name)"
        case .invalidResponse(let msg):
            return "MCP invalid response: \(msg)"
        case .timeout(let msg):
            return "MCP timeout: \(msg)"
        }
    }
}

