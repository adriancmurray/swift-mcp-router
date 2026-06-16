import Foundation
import SwiftMCP

/// Exposure modes defining how server tools are shown to the host LLM
public enum ExposureMode: String, Codable, Sendable {
    case routed
    case direct
}

/// Per-tool overrides (enabled/disabled, rename, redescribe)
public struct ToolOverride: Codable, Sendable, Equatable {
    public var enabled: Bool?
    public var nameOverride: String?
    public var descriptionOverride: String?
    
    public init(enabled: Bool? = nil, nameOverride: String? = nil, descriptionOverride: String? = nil) {
        self.enabled = enabled
        self.nameOverride = nameOverride
        self.descriptionOverride = descriptionOverride
    }
}

/// Configured entry for an MCP server in router_config.json.
///
/// Two transport shapes coexist: a **local stdio** server carries `command`
/// (+ `args`/`env`); a **remote (hosted)** server carries `url` (+ optional
/// auth `headers`). `command` is therefore optional — a remote entry has none.
/// Header values may contain `${vault:NAME}` references resolved by the Vault
/// broker at connect, exactly like env values, so auth tokens never sit in
/// plaintext in router_config.json.
public struct ServerEntry: Codable, Sendable, Equatable {
    public var command: String?
    public var args: [String]?
    public var env: [String: String]?
    /// Remote (hosted) endpoint URL. When set, the router dials this over
    /// Streamable HTTP instead of spawning a child process.
    public var url: String?
    /// Auth/config headers sent with each request to a remote endpoint. May
    /// contain `${vault:NAME}` references.
    public var headers: [String: String]?
    public var disabled: Bool?
    public var tools: [String: ToolOverride]?
    public var exposure: ExposureMode?

    public init(command: String? = nil, args: [String]? = nil, env: [String: String]? = nil, url: String? = nil, headers: [String: String]? = nil, disabled: Bool? = nil, tools: [String: ToolOverride]? = nil, exposure: ExposureMode? = nil) {
        self.command = command
        self.args = args
        self.env = env
        self.url = url
        self.headers = headers
        self.disabled = disabled
        self.tools = tools
        self.exposure = exposure
    }
}

/// A named group of servers in router_config.json
public struct Namespace: Codable, Sendable, Equatable {
    public var servers: [String]
    public var description: String?
    
    public init(servers: [String], description: String? = nil) {
        self.servers = servers
        self.description = description
    }
}

/// Root structure of ~/.agent/router_config.json
public struct RouterConfig: Codable, Sendable, Equatable {
    public var mcpServers: [String: ServerEntry]
    public var namespaces: [String: Namespace]?
    
    public init(mcpServers: [String: ServerEntry] = [:], namespaces: [String: Namespace]? = nil) {
        self.mcpServers = mcpServers
        self.namespaces = namespaces
    }
}

/// Resolved representation of a server for logic operations
public struct ServerInfo: Sendable, Equatable, Identifiable {
    public var id: String { name }
    public var name: String
    public var command: String
    public var args: [String]
    public var env: [String: String]
    /// Remote (hosted) endpoint URL, or nil for a local stdio server.
    public var url: String?
    /// Auth/config headers for a remote endpoint (may carry `${vault:NAME}`).
    public var headers: [String: String]
    public var disabled: Bool
    public var tools: [String: ToolOverride]
    public var exposure: ExposureMode
    public var active: Bool

    /// True when this server is reached over the network rather than spawned.
    public var isRemote: Bool { url != nil }

    public init(name: String, command: String, args: [String] = [], env: [String: String] = [:], url: String? = nil, headers: [String: String] = [:], disabled: Bool = false, tools: [String: ToolOverride] = [:], exposure: ExposureMode = .routed, active: Bool = true) {
        self.name = name
        self.command = command
        self.args = args
        self.env = env
        self.url = url
        self.headers = headers
        self.disabled = disabled
        self.tools = tools
        self.exposure = exposure
        self.active = active
    }
}

/// Structure representing an agent skill (markdown with YAML frontmatter)
public struct Skill: Codable, Sendable, Equatable, Identifiable {
    public var id: String { slug }
    public var slug: String
    public var title: String
    public var description: String?
    public var active: Bool
    public var tags: [String]
    public var body: String
    
    public init(slug: String, title: String, description: String? = nil, active: Bool = true, tags: [String] = [], body: String = "") {
        self.slug = slug
        self.title = title
        self.description = description
        self.active = active
        self.tags = tags
        self.body = body
    }
}

/// Activation state of an editor instruction rule in rules_state.json
public struct RuleState: Codable, Sendable, Equatable {
    public var isActive: Bool
    public var isGlobal: Bool
    
    public init(isActive: Bool, isGlobal: Bool) {
        self.isActive = isActive
        self.isGlobal = isGlobal
    }
}

/// Target editor supported for rule deployment
public enum RuleEditor: String, Codable, Sendable {
    case cursor
    case cline
    case copilot
    case kiro
    case generic
}

/// Information about a rule file inside rules/
public struct RuleInfo: Sendable, Equatable, Identifiable {
    public var id: String { filename }
    public var filename: String
    public var editor: RuleEditor
    public var isActive: Bool
    public var isGlobal: Bool
    
    public init(filename: String, editor: RuleEditor, isActive: Bool = true, isGlobal: Bool = true) {
        self.filename = filename
        self.editor = editor
        self.isActive = isActive
        self.isGlobal = isGlobal
    }
}

/// Harvested tool schema representation
public struct ToolDefinition: Codable, Sendable {
    public var name: String
    public var description: String?
    public var inputSchema: AnyCodable?
    
    public init(name: String, description: String? = nil, inputSchema: AnyCodable? = nil) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

/// Flat catalog entry representing a single tool and its full JSON schema
public struct IndexableToolRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(serverName)__\(name)" }
    public var name: String
    public var description: String
    public var serverName: String
    public var schemaJSON: String
    
    public init(name: String, description: String, serverName: String, schemaJSON: String) {
        self.name = name
        self.description = description
        self.serverName = serverName
        self.schemaJSON = schemaJSON
    }
}

public typealias RulesState = [String: RuleState]
public typealias Usage = [String: Int]

