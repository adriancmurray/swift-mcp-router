import XCTest
import SwiftMCP
import SwiftMCPStore
import SwiftMCPOps

final class RouterTests: XCTestCase {
    var tempDir: URL!
    var store: StoreManager!
    var mockScriptURL: URL!
    
    override func setUpWithError() throws {
        super.setUp()
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = StoreManager(rootURL: tempDir)
        try store.ensureScaffold()
        
        // Write the mock MCP server Swift script
        mockScriptURL = tempDir.appendingPathComponent("mock_server.swift")
        let scriptContent = """
        import Foundation
        let stdIn = FileHandle.standardInput
        var lineBuffer = Data()
        
        func log(_ msg: String) {
            if let data = (msg + "\\n").data(using: .utf8) {
                FileHandle.standardError.write(data)
            }
        }
        
        log("Mock server started")
        do {
            for try await byte in stdIn.bytes {
                if byte == 10 {
                    if let line = String(data: lineBuffer, encoding: .utf8) {
                        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        log("Mock received: \\(trimmed)")
                        if trimmed.contains("initialize") {
                            let resp = "{\\"jsonrpc\\": \\"2.0\\", \\"id\\": 1, \\"result\\": {\\"protocolVersion\\": \\"2024-11-05\\", \\"capabilities\\": {}, \\"serverInfo\\": {\\"name\\": \\"mock\\", \\"version\\": \\"1.0.0\\"}}}\\n"
                            FileHandle.standardOutput.write(resp.data(using: .utf8)!)
                        } else if trimmed.contains("tools") && trimmed.contains("call") {
                            let resp = "{\\"jsonrpc\\": \\"2.0\\", \\"id\\": 2, \\"result\\": {\\"content\\": [{\\"type\\": \\"text\\", \\"text\\": \\"hello from swift script\\"}]}}\\n"
                            FileHandle.standardOutput.write(resp.data(using: .utf8)!)
                        }
                    }
                    lineBuffer.removeAll()
                } else if byte != 13 {
                    lineBuffer.append(byte)
                }
            }
        } catch {
            log("Mock error: \\(error)")
        }
        """
        try scriptContent.write(to: mockScriptURL, atomically: true, encoding: .utf8)
    }
    
    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }
    
    func testOrchestratorLifecycleAndRouting() async throws {
        // Setup direct server entry pointing to xcrun swift <script>
        let serverEntry = ServerEntry(
            command: "/usr/bin/xcrun",
            args: ["swift", mockScriptURL.path],
            env: [:],
            disabled: false,
            tools: [
                "get_message": ToolOverride(enabled: true, nameOverride: "say_hello", descriptionOverride: "Say Hello")
            ],
            exposure: .direct
        )
        try store.addServer(name: "test-server", entry: serverEntry)
        
        // Pre-populate schema JSON cache
        let schemaDir = store.schemaDirURL(for: "test-server")
        try FileManager.default.createDirectory(at: schemaDir, withIntermediateDirectories: true)
        
        let toolDef = ToolDefinition(
            name: "get_message",
            description: "Get a message",
            inputSchema: AnyCodable(["type": "object"])
        )
        let toolDefData = try JSONEncoder().encode(toolDef)
        try toolDefData.write(to: schemaDir.appendingPathComponent("get_message.json"))
        
        // Instantiate Orchestrator with 500ms idle reap timeout
        let orchestrator = ChildMCPOrchestrator(namespace: nil, idleMs: 500)
        await orchestrator.loadFromStore(store: store)
        
        // 1. Verify Catalog and Exposed Tools
        let directTools = await orchestrator.directExposedTools(store: store)
        XCTAssertEqual(directTools.count, 1)
        XCTAssertEqual(directTools[0].name, "test-server__say_hello")
        XCTAssertEqual(directTools[0].description, "Say Hello")
        
        let servers = await orchestrator.listServers(store: store)
        XCTAssertEqual(servers.count, 1)
        XCTAssertEqual(servers[0].name, "test-server")
        XCTAssertEqual(servers[0].active, true)
        XCTAssertEqual(servers[0].warm, false) // Starts cold
        
        // 2. Verify Execution Routing (lazy spawn + warm connection)
        let callResult = try await orchestrator.callTool(
            prefixedName: "test-server__say_hello",
            arguments: [:],
            store: store
        )
        XCTAssertEqual(callResult.isError, nil)
        XCTAssertEqual(callResult.content.count, 1)
        let firstContent = callResult.content[0].value as? [String: Any]
        XCTAssertEqual(firstContent?["type"] as? String, "text")
        XCTAssertEqual(firstContent?["text"] as? String, "hello from swift script")
        
        // Verify server is now warm
        let serversWarm = await orchestrator.listServers(store: store)
        XCTAssertEqual(serversWarm[0].warm, true)
        
        // 3. Verify Idle Reaping (timeout kills connection)
        try await Task.sleep(nanoseconds: 800_000_000) // 800ms (> 500ms idle)
        
        let serversCold = await orchestrator.listServers(store: store)
        XCTAssertEqual(serversCold[0].warm, false) // Reaped!
        
        // 4. Verify release_server and use_server
        await orchestrator.releaseServer(serverName: "test-server")
        let serversReleased = await orchestrator.listServers(store: store)
        XCTAssertEqual(serversReleased[0].active, false)
        
        let toolsAfterRelease = await orchestrator.directExposedTools(store: store)
        XCTAssertEqual(toolsAfterRelease.count, 0) // Excluded from active set
        
        _ = try await orchestrator.useServer(serverName: "test-server", store: store)
        let serversReactivated = await orchestrator.listServers(store: store)
        XCTAssertEqual(serversReactivated[0].active, true)
        XCTAssertEqual(serversReactivated[0].warm, true) // Warming triggered
        
        await orchestrator.shutdown()
    }
}
