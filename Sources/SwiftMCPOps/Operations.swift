import Foundation
import SwiftMCP
import SwiftMCPStore

/// Struct representing a harvested result for a server
public struct HarvestResult: Sendable, Codable, Equatable {
    public let server: String
    public let toolCount: Int
    public let ok: Bool
    public let error: String?
    
    public init(server: String, toolCount: Int, ok: Bool, error: String? = nil) {
        self.server = server
        self.toolCount = toolCount
        self.ok = ok
        self.error = error
    }
}

/// Operations orchestrator running over the StoreManager and SwiftMCP connection layer
public final class Operations: Sendable {
    private let store: StoreManager
    
    public init(store: StoreManager) {
        self.store = store
    }
    
    // MARK: - Servers Management
    
    public func serversList() async throws -> [ServerInfo] {
        return store.listServers()
    }
    
    public func serverAdd(name: String, command: String, args: [String]?, env: [String: String]?, disabled: Bool?) async throws -> ServerInfo {
        let entry = ServerEntry(
            command: command,
            args: args,
            env: env,
            disabled: disabled
        )
        try store.addServer(name: name, entry: entry)
        
        let servers = store.listServers()
        guard let found = servers.first(where: { $0.name == name }) else {
            throw MCPError.connectionFailed("Failed to verify added server \"\(name)\"")
        }
        
        // Best-effort auto-harvest if server is active on add
        if found.active {
            do {
                _ = try await harvest(serverName: name)
            } catch {
                print("[Operations] auto-harvest failed on add for \(name): \(error.localizedDescription)")
            }
        }
        
        return found
    }
    
    public func serverToggle(name: String, active: Bool) async throws -> ServerInfo {
        try store.toggleServer(name: name, active: active)
        let servers = store.listServers()
        guard let found = servers.first(where: { $0.name == name }) else {
            throw MCPError.connectionFailed("Failed to find server \"\(name)\" after toggle")
        }
        return found
    }
    
    public func serverRemove(name: String) async throws -> String {
        try store.removeServer(name: name)
        return name
    }
    
    // MARK: - Schema Harvesting
    
    /// Connect to a server, retrieve list of tools, write schemas to ~/.agent/mcp/schemas/<serverName>/*.json
    public func harvest(serverName: String? = nil) async throws -> [HarvestResult] {
        try store.ensureScaffold()
        
        let targets: [ServerInfo]
        if let name = serverName {
            let list = store.listServers()
            guard let found = list.first(where: { $0.name == name }) else {
                throw MCPError.connectionFailed("Server \"\(name)\" not found")
            }
            targets = [found]
        } else {
            // All active servers (excluding router itself)
            targets = store.listServers().filter { $0.active && $0.name != "semantic-mcp-router" }
        }
        
        var results: [HarvestResult] = []
        
        for s in targets {
            guard s.active else {
                results.append(HarvestResult(server: s.name, toolCount: 0, ok: false, error: "Server is disabled"))
                continue
            }
            
            let transport = StdioTransport(
                serverName: s.name,
                command: s.command,
                args: s.args,
                env: s.env
            )
            let client = MCPClient(
                transport: transport,
                clientName: "SwiftMCPHarvest-\(s.name)",
                clientVersion: "1.0.0"
            )
            
            do {
                try await client.connect()
                let tools = try await client.listTools()
                
                let definitions = tools.map {
                    ToolDefinition(name: $0.name, description: $0.description, inputSchema: $0.inputSchema)
                }
                
                try store.writeToolSchemas(serverName: s.name, tools: definitions)
                results.append(HarvestResult(server: s.name, toolCount: definitions.count, ok: true))
                
                await client.close()
            } catch {
                results.append(HarvestResult(
                    server: s.name,
                    toolCount: 0,
                    ok: false,
                    error: "Harvest error: \(error.localizedDescription)"
                ))
                await client.close()
            }
        }
        
        return results
    }
    
    // MARK: - One-Shot Tool Call Resolution & Execution
    
    /// Resolve a prefixed "<server>__<exposedName>" to its child server info and original name, applying overrides
    public func resolveToolCallTarget(prefixedName: String, namespace: String? = nil) throws -> (server: ServerInfo, originalName: String) {
        guard let separatorRange = prefixedName.range(of: "__") else {
            throw MCPError.connectionFailed("Invalid prefixed tool name \"\(prefixedName)\" (expected '<server>__<tool>')")
        }
        
        let serverName = String(prefixedName[..<separatorRange.lowerBound])
        let exposedName = String(prefixedName[separatorRange.upperBound...])
        
        let resolvedServers = try store.resolveServersForNamespace(namespace)
        guard let server = resolvedServers.first(where: { $0.name == serverName }) else {
            if let ns = namespace {
                throw MCPError.connectionFailed("Server \"\(serverName)\" is not in namespace \"\(ns)\"")
            } else {
                throw MCPError.connectionFailed("Server \"\(serverName)\" not found")
            }
        }
        
        guard server.active else {
            throw MCPError.connectionFailed("Server \"\(serverName)\" is disabled")
        }
        
        var originalName = exposedName
        for (orig, override) in server.tools {
            if override.nameOverride == exposedName {
                originalName = orig
                break
            }
        }
        
        // Check if disabled via override
        if let ov = server.tools[originalName], ov.enabled == false {
            throw MCPError.connectionFailed("Tool \"\(prefixedName)\" is disabled via tool overrides")
        }
        
        return (server, originalName)
    }
    
    /// Spawn server transport, run initialization handshake, call target tool once, harvest logs, shut down cleanly
    public func toolCall(
        prefixedName: String,
        argsObject: [String: AnyCodable] = [:],
        namespace: String? = nil,
        timeoutMs: Int = 30000
    ) async throws -> MCPCallToolResult {
        let (server, originalName) = try resolveToolCallTarget(prefixedName: prefixedName, namespace: namespace)
        
        let transport = StdioTransport(
            serverName: server.name,
            command: server.command,
            args: server.args,
            env: server.env
        )
        let client = MCPClient(
            transport: transport,
            clientName: "SwiftMCPOneshot-\(server.name)",
            clientVersion: "1.0.0"
        )
        
        // Perform connection and execution with a cooperative timeout
        return try await withThrowingTaskGroup(of: MCPCallToolResult.self) { group in
            group.addTask {
                do {
                    try await client.connect()
                    self.store.recordToolUse(toolName: prefixedName)
                    let result = try await client.callTool(named: originalName, arguments: argsObject)
                    await client.close()
                    return result
                } catch {
                    await client.close()
                    throw error
                }
            }
            
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutMs) * 1_000_000)
                await client.close()
                throw MCPError.timeout("Tool call \"\(prefixedName)\" timed out after \(timeoutMs)ms")
            }
            
            do {
                let result = try await group.next()!
                group.cancelAll()
                return result
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }
}
