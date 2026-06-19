import Foundation
import SwiftMCP
import SwiftMCPStore

public struct ClientTool: Codable, Sendable {
    public let name: String
    public let description: String?
    public let inputSchema: AnyCodable?
    
    public init(name: String, description: String?, inputSchema: AnyCodable?) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

public struct ServerListInfo: Codable, Sendable {
    public let name: String
    public let description: String
    public let active: Bool
    public let warm: Bool
    public let toolCount: Int
    /// The unambiguous discovery state, computed from (toolCount, warm,
    /// last harvest/connect error) — never inferred downstream from toolCount.
    public let state: DiscoveryState
    /// The connect/harvest error reason, when one was captured this session.
    public let error: String?

    public init(name: String, description: String, active: Bool, warm: Bool, toolCount: Int, state: DiscoveryState, error: String? = nil) {
        self.name = name
        self.description = description
        self.active = active
        self.warm = warm
        self.toolCount = toolCount
        self.state = state
        self.error = error
    }
}

private struct ResolvedToolTarget: Sendable {
    let serverName: String
    let originalName: String
}

/// The CENTRAL MCP router orchestrator managing the connection pool of warm child servers,
/// active session namespaces, tool catalog rebuilding, indexing, and natural-language search.
public actor ChildMCPOrchestrator {
    private let namespace: String?
    private let idleMs: Int
    
    private var clients: [String: MCPClient] = [:]
    private var idleTasks: [String: Task<Void, Never>] = [:]
    
    private var catalog: [IndexableToolRecord] = []
    private var exposedToReal: [String: ResolvedToolTarget] = [:]
    private var activeSet: Set<String>?
    private var knownServerNames: Set<String> = []
    /// Last connect/harvest error per server this session, so `listServers` can
    /// report NEEDS_AUTH/FAILED with a real reason instead of a bare "0 tools".
    /// A successful harvest clears the entry.
    private var harvestErrors: [String: String] = [:]
    
    private let simulator = SemanticIndexSimulator()
    
    public init(namespace: String? = nil, idleMs: Int = 120_000) {
        self.namespace = namespace
        self.idleMs = idleMs
    }
    
    deinit {
        // Safe teardown
    }
    
    private func eligibleServers(store: StoreManager) -> [ServerInfo] {
        let resolved = (try? store.resolveServersForNamespace(namespace)) ?? []
        return resolved.filter { $0.active && $0.name != "semantic-mcp-router" }
    }
    
    /// Boot-time preparation to ensure direct-exposure servers are cached
    public func ensureDirectSchemasCached(store: StoreManager) async {
        let eligible = eligibleServers(store: store)
        let ops = Operations(store: store)
        for s in eligible {
            guard s.exposure == .direct else { continue }
            let hasCached = catalog.contains { $0.serverName == s.name }
            if hasCached { continue }
            FileHandle.standardError.write("[Orchestrator] Direct server \"\(s.name)\" has no cached schema. Harvesting...\n".data(using: .utf8)!)
            do {
                let results = try await ops.harvest(serverName: s.name)
                recordHarvest(results)
            } catch {
                harvestErrors[s.name] = error.localizedDescription
                FileHandle.standardError.write("[Orchestrator] Harvest of \"\(s.name)\" failed: \(error.localizedDescription)\n".data(using: .utf8)!)
            }
        }
        rebuildCatalog(store: store)
        setIndex()
    }
    
    /// First-class tools list for direct-exposure servers
    public func directExposedTools(store: StoreManager) -> [ClientTool] {
        let eligible = eligibleServers(store: store)
        let directNames = Set(eligible.filter { $0.exposure == .direct }.map { $0.name })
        let active = activeSet ?? []
        
        let filtered = catalog.filter { directNames.contains($0.serverName) && active.contains($0.serverName) }
        
        return filtered.compactMap { rec in
            let data = rec.schemaJSON.data(using: .utf8) ?? Data()
            guard let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return ClientTool(name: rec.name, description: rec.description, inputSchema: nil)
            }
            let inputSchemaObj = raw["inputSchema"]
            let inputSchemaData = try? JSONSerialization.data(withJSONObject: inputSchemaObj ?? [:])
            let inputSchema = try? JSONDecoder().decode(AnyCodable.self, from: inputSchemaData ?? Data())
            
            return ClientTool(
                name: rec.name,
                description: rec.description,
                inputSchema: inputSchema
            )
        }.sorted { $0.name.compare($1.name) == .orderedAscending }
    }
    
    public func isDirectTool(prefixedName: String, store: StoreManager) -> Bool {
        return directExposedTools(store: store).contains { $0.name == prefixedName }
    }
    
    /// Hot-reload: re-read configuration, update active set, rebuild index
    public func rebuild(store: StoreManager) async {
        if activeSet != nil {
            let eligibleNames = Set(eligibleServers(store: store).map { $0.name })
            let known = knownServerNames
            
            var currentActive = activeSet ?? []
            for name in eligibleNames {
                if !known.contains(name) { currentActive.insert(name) }
            }
            for name in currentActive {
                if !eligibleNames.contains(name) { currentActive.remove(name) }
            }
            activeSet = currentActive
            knownServerNames = eligibleNames
        }
        
        rebuildCatalog(store: store)
        setIndex()
        await ensureDirectSchemasCached(store: store)
    }
    
    /// Initial load of catalog from disk
    public func loadFromStore(store: StoreManager) async {
        try? store.ensureScaffold()
        rebuildCatalog(store: store)
        setIndex()
        await ensureDirectSchemasCached(store: store)
    }
    
    private func rebuildCatalog(store: StoreManager) {
        let eligible = eligibleServers(store: store)
        let eligibleNames = Set(eligible.map { $0.name })
        
        if activeSet == nil {
            activeSet = eligibleNames
            knownServerNames = eligibleNames
        }
        
        let indexable = store.listIndexableTools().filter { eligibleNames.contains($0.serverName) }
        
        catalog = []
        exposedToReal.removeAll()
        
        var overridesByServer: [String: [String: ToolOverride]] = [:]
        for s in eligible {
            overridesByServer[s.name] = s.tools
        }
        
        for rec in indexable {
            let prefixed = "\(rec.serverName)__\(rec.name)"
            catalog.append(IndexableToolRecord(
                name: prefixed,
                description: rec.description,
                serverName: rec.serverName,
                schemaJSON: rec.schemaJSON
            ))
            
            let overrides = overridesByServer[rec.serverName] ?? [:]
            var originalName = rec.name
            for (orig, ov) in overrides {
                if ov.nameOverride == rec.name {
                    originalName = orig
                    break
                }
            }
            exposedToReal[prefixed] = ResolvedToolTarget(serverName: rec.serverName, originalName: originalName)
        }
    }
    
    private func setIndex() {
        let active = activeSet ?? []
        let visible = catalog.filter { active.contains($0.serverName) }
        let toolsForIndex = visible.map { rec in
            IndexableTool(
                name: rec.name,
                description: rec.description,
                serverName: rec.serverName,
                schemaJSON: rec.schemaJSON,
                estimatedTokens: rec.schemaJSON.count / 4
            )
        }
        simulator.loadTools(toolsForIndex)
    }
    
    /// Natural-language intent search against cached tool schemas
    public func search(query: String, limit: Int = 5) -> [SemanticSearchResult] {
        return simulator.search(query: query, topK: limit)
    }
    
    /// Fold harvest results into the per-server error map: a failure records its
    /// reason; a success clears any stale error so a recovered server reads clean.
    private func recordHarvest(_ results: [HarvestResult]) {
        for r in results {
            if r.ok {
                harvestErrors[r.server] = nil
            } else if let err = r.error {
                harvestErrors[r.server] = err
            }
        }
    }

    /// List active/warm status of all eligible child servers, each tagged with an
    /// unambiguous `DiscoveryState` derived from (toolCount, warm, last error).
    public func listServers(store: StoreManager) -> [ServerListInfo] {
        let eligible = eligibleServers(store: store)
        var counts: [String: Int] = [:]
        for t in catalog {
            counts[t.serverName, default: 0] += 1
        }
        return eligible.map { s in
            let count = counts[s.name, default: 0]
            let warm = clients.keys.contains(s.name)
            let err = harvestErrors[s.name]
            let target = s.isRemote ? (s.url ?? "remote") : ([s.command] + s.args).joined(separator: " ")
            let state = DiscoveryState.classify(.init(
                toolCount: count,
                harvestError: err,
                // A warm client or a recorded harvest outcome both mean we tried.
                attempted: warm || err != nil
            ))
            let description = "\(count) tool\(count == 1 ? "" : "s") — \(target)"
            return ServerListInfo(
                name: s.name,
                description: description,
                active: activeSet?.contains(s.name) ?? true,
                warm: warm,
                toolCount: count,
                state: state,
                error: err
            )
        }.sorted { $0.name.compare($1.name) == .orderedAscending }
    }
    
    /// Get an active warm MCP client for the given server. Spawns if not already running.
    public func getClient(for server: ServerInfo, clientName: String = "SwiftMCPRouter") async throws -> MCPClient {
        if let client = clients[server.name] {
            resetIdleTimer(for: server)
            return client
        }
        
        FileHandle.standardError.write("[Orchestrator] \(server.isRemote ? "Connecting to remote" : "Spawning child") server: \(server.name)\n".data(using: .utf8)!)

        let transport = TransportFactory.make(for: server)

        let client = MCPClient(
            transport: transport,
            clientName: clientName,
            clientVersion: "1.0.0"
        )
        
        try await client.connect()
        clients[server.name] = client
        
        resetIdleTimer(for: server)
        return client
    }
    
    /// execute_tool: resolves prefixes and routes the request to a warm server
    public func callTool(prefixedName: String, arguments: [String: AnyCodable]?, store: StoreManager) async throws -> MCPCallToolResult {
        let serverName: String
        let originalName: String
        
        if let resolved = exposedToReal[prefixedName] {
            serverName = resolved.serverName
            originalName = resolved.originalName
        } else {
            guard let range = prefixedName.range(of: "__") else {
                throw MCPError.connectionFailed("Invalid prefixed tool name \"\(prefixedName)\" (expected '<server>__<tool>')")
            }
            serverName = String(prefixedName[..<range.lowerBound])
            originalName = String(prefixedName[range.upperBound...])
        }
        
        let eligible = eligibleServers(store: store)
        guard let s = eligible.first(where: { $0.name == serverName }) else {
            throw MCPError.connectionFailed(
                namespace != nil
                ? "Server \"\(serverName)\" is not eligible (disabled or not in namespace \"\(namespace!)\")"
                : "Server \"\(serverName)\" is not eligible (disabled or unknown)"
            )
        }
        
        guard activeSet?.contains(serverName) == true else {
            throw MCPError.connectionFailed("Server \"\(serverName)\" is not active in this session (use use_server to enable it)")
        }
        
        let client = try await getClient(for: s)
        store.recordToolUse(toolName: prefixedName)
        
        do {
            let result = try await client.callTool(named: originalName, arguments: arguments)
            resetIdleTimer(for: s)
            return result
        } catch {
            resetIdleTimer(for: s)
            throw error
        }
    }
    
    /// use_server: pulls server into active set, harvests if missing, and warms it
    public func useServer(serverName: String, store: StoreManager) async throws -> [String] {
        let eligible = eligibleServers(store: store)
        guard let info = eligible.first(where: { $0.name == serverName }) else {
            throw MCPError.connectionFailed(
                namespace != nil
                ? "Server \"\(serverName)\" is not eligible (disabled or not in namespace \"\(namespace!)\")"
                : "Server \"\(serverName)\" is not eligible (disabled or unknown)"
            )
        }
        
        if activeSet == nil {
            activeSet = Set(eligible.map { $0.name })
        }
        activeSet?.insert(serverName)
        
        let hasCached = catalog.contains { $0.serverName == serverName }
        if !hasCached {
            let ops = Operations(store: store)
            do {
                let results = try await ops.harvest(serverName: serverName)
                recordHarvest(results)
            } catch {
                harvestErrors[serverName] = error.localizedDescription
                FileHandle.standardError.write("[Orchestrator] On-the-fly harvest of \"\(serverName)\" failed: \(error.localizedDescription)\n".data(using: .utf8)!)
            }
        }
        
        rebuildCatalog(store: store)
        setIndex()
        
        _ = try await getClient(for: info)
        
        return catalog
            .filter { $0.serverName == serverName }
            .map { $0.name }
            .sorted()
    }
    
    /// release_server: drops server from active set and shuts it down
    public func releaseServer(serverName: String) async {
        if activeSet == nil {
            let eligibleNames = Set(clients.keys)
            activeSet = eligibleNames
        }
        activeSet?.remove(serverName)
        await reap(serverName)
        setIndex()
    }
    
    /// Reap a warm server connection immediately
    public func reap(_ serverName: String) async {
        guard let client = clients.removeValue(forKey: serverName) else { return }
        idleTasks.removeValue(forKey: serverName)?.cancel()
        FileHandle.standardError.write("[Orchestrator] Reaping child server: \(serverName) due to idle timeout\n".data(using: .utf8)!)
        await client.close()
    }
    
    /// Reap all warm connections (e.g., on config reload or shutdown)
    public func shutdown() async {
        let activeServers = Array(clients.keys)
        for name in activeServers {
            await reap(name)
        }
    }
    
    /// Keep-alive management: restarts the idle reap timer
    private func resetIdleTimer(for server: ServerInfo) {
        let serverName = server.name
        idleTasks[serverName]?.cancel()
        
        idleTasks[serverName] = Task {
            do {
                try await Task.sleep(nanoseconds: UInt64(idleMs) * 1_000_000)
                await self.reap(serverName)
            } catch {
                // Task cancelled on new activity
            }
        }
    }
}
