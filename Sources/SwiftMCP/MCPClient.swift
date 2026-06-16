import Foundation

/// MCP Tool schema representation
public struct MCPTool: Codable, Sendable {
    public let name: String
    public let description: String?
    public let inputSchema: AnyCodable?
    
    public init(name: String, description: String?, inputSchema: AnyCodable?) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

/// Result of listTools call
public struct MCPListToolsResult: Codable, Sendable {
    public let tools: [MCPTool]
    
    public init(tools: [MCPTool]) {
        self.tools = tools
    }
}

/// Result of callTool call
public struct MCPCallToolResult: Codable, Sendable {
    public let content: [AnyCodable]
    public let isError: Bool?
    
    public init(content: [AnyCodable], isError: Bool?) {
        self.content = content
        self.isError = isError
    }
}

/// Actor representing a client session connected to an MCP server
public actor MCPClient {
    private let transport: any MCPTransport
    private let clientName: String
    private let clientVersion: String
    
    private var nextId: Int = 1
    private var pendingRequests: [JSONRPCID: CheckedContinuation<JSONRPCResponse, any Error>] = [:]
    private var isInitialized: Bool = false
    private var readTask: Task<Void, Never>?
    
    public init(transport: any MCPTransport, clientName: String = "SwiftMCPClient", clientVersion: String = "1.0.0") {
        self.transport = transport
        self.clientName = clientName
        self.clientVersion = clientVersion
    }
    
    deinit {
        let pReqs = pendingRequests
        let rTask = readTask
        Task {
            rTask?.cancel()
            for (_, continuation) in pReqs {
                continuation.resume(throwing: MCPError.processNotRunning)
            }
        }
    }
    
    /// Connect to the server, perform handshake initialization
    public func connect() async throws {
        let stream = try await transport.start()
        startReadLoop(stream: stream)
        
        let initParams: [String: AnyCodable] = [
            "protocolVersion": .string("2024-11-05"),
            "capabilities": .dictionary([:]),
            "clientInfo": .dictionary([
                "name": .string(clientName),
                "version": .string(clientVersion)
            ])
        ]
        
        do {
            let resp = try await sendRequest(method: "initialize", params: initParams)
            if let error = resp.error {
                throw error
            }
            
            // Send initialized notification
            try await sendNotification(method: "notifications/initialized", params: nil)
            isInitialized = true
        } catch {
            await close()
            throw error
        }
    }
    
    /// List available tools from the server
    public func listTools() async throws -> [MCPTool] {
        guard isInitialized else {
            throw MCPError.connectionFailed("Session not initialized")
        }
        let resp = try await sendRequest(method: "tools/list", params: nil)
        guard let result = resp.result else {
            throw MCPError.invalidResponse("listTools response missing result")
        }
        let data = try JSONEncoder().encode(result)
        let listResult = try JSONDecoder().decode(MCPListToolsResult.self, from: data)
        return listResult.tools
    }
    
    /// Invoke a tool by name with arguments
    public func callTool(named name: String, arguments: [String: AnyCodable]?) async throws -> MCPCallToolResult {
        guard isInitialized else {
            throw MCPError.connectionFailed("Session not initialized")
        }
        let params: [String: AnyCodable] = [
            "name": .string(name),
            "arguments": arguments != nil ? .dictionary(arguments!) : .null
        ]
        let resp = try await sendRequest(method: "tools/call", params: params)
        guard let result = resp.result else {
            throw MCPError.invalidResponse("callTool response missing result")
        }
        let data = try JSONEncoder().encode(result)
        return try JSONDecoder().decode(MCPCallToolResult.self, from: data)
    }
    
    /// Clean up session and stop transport
    public func close() async {
        readTask?.cancel()
        readTask = nil
        await transport.close()
        handleStreamFinish()
    }
    
    // MARK: - Private helpers
    
    private func startReadLoop(stream: AsyncStream<String>) {
        self.readTask = Task { [weak self] in
            let decoder = JSONDecoder()
            for await line in stream {
                guard let self = self else { break }
                guard let data = line.data(using: .utf8) else { continue }
                do {
                    let msg = try decoder.decode(JSONRPCMessage.self, from: data)
                    await self.handleIncomingMessage(msg)
                } catch {
                    mcpLog("[MCPClient] Failed to parse line: \(line). Error: \(error)")
                }
            }
            await self?.handleStreamFinish()
        }
    }
    
    private func handleIncomingMessage(_ message: JSONRPCMessage) {
        switch message {
        case .response(let resp):
            if let continuation = pendingRequests.removeValue(forKey: resp.id) {
                continuation.resume(returning: resp)
            }
        case .request(let req):
            mcpLog("[MCPClient] Server request not supported: \(req.method)")
        case .notification(let notif):
            mcpLog("[MCPClient] Server notification: \(notif.method)")
        }
    }
    
    private func handleStreamFinish() {
        for (_, continuation) in pendingRequests {
            continuation.resume(throwing: MCPError.processNotRunning)
        }
        pendingRequests.removeAll()
    }
    
    private func sendRequest(method: String, params: [String: AnyCodable]?) async throws -> JSONRPCResponse {
        let reqId = JSONRPCID.int(self.nextId)
        self.nextId += 1
        
        let request = JSONRPCRequest(id: reqId, method: method, params: params)
        let encoder = JSONEncoder()
        let data = try encoder.encode(request)
        guard let requestStr = String(data: data, encoding: .utf8) else {
            throw MCPError.connectionFailed("Failed to serialize request")
        }
        
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.pendingRequests[reqId] = continuation
                
                Task {
                    do {
                        try await self.transport.send(message: requestStr)
                    } catch {
                        await self.failContinuation(id: reqId, error: error)
                    }
                }
            }
        } onCancel: {
            Task {
                await self.cancelRequest(id: reqId)
            }
        }
    }
    
    private func failContinuation(id: JSONRPCID, error: any Error) {
        if let continuation = pendingRequests.removeValue(forKey: id) {
            continuation.resume(throwing: error)
        }
    }
    
    private func cancelRequest(id: JSONRPCID) {
        if let continuation = pendingRequests.removeValue(forKey: id) {
            continuation.resume(throwing: CancellationError())
        }
    }
    
    private func sendNotification(method: String, params: [String: AnyCodable]?) async throws {
        let notif = JSONRPCNotification(method: method, params: params)
        let encoder = JSONEncoder()
        let data = try encoder.encode(notif)
        guard let notifStr = String(data: data, encoding: .utf8) else {
            throw MCPError.connectionFailed("Failed to serialize notification")
        }
        try await transport.send(message: notifStr)
    }
}
