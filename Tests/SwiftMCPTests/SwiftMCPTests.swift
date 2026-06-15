import XCTest
@testable import SwiftMCP

actor MockTransport: MCPTransport {
    var messagesSent: [String] = []
    var stdoutContinuation: AsyncStream<String>.Continuation?
    var responseProvider: (@Sendable (String) -> String?)?
    
    func start() async throws -> AsyncStream<String> {
        print("[MockTransport] start() called", terminator: "\n"); fflush(nil)
        return AsyncStream<String> { continuation in
            self.stdoutContinuation = continuation
        }
    }
    
    func send(message: String) async throws {
        print("[MockTransport] send() message: \(message)", terminator: "\n"); fflush(nil)
        messagesSent.append(message)
        if let response = responseProvider?(message) {
            print("[MockTransport] responseProvider found response, yielding: \(response)", terminator: "\n"); fflush(nil)
            stdoutContinuation?.yield(response)
        } else {
            print("[MockTransport] responseProvider returned nil for message", terminator: "\n"); fflush(nil)
        }
    }
    
    func close() async {
        print("[MockTransport] close() called", terminator: "\n"); fflush(nil)
        stdoutContinuation?.finish()
        stdoutContinuation = nil
    }
    
    func setResponseProvider(_ provider: @escaping @Sendable (String) -> String?) {
        self.responseProvider = provider
    }
}

final class SwiftMCPTests: XCTestCase {
    
    func testJSONRPCIDCodable() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        
        let idInt = JSONRPCID.int(42)
        let dataInt = try encoder.encode(idInt)
        XCTAssertEqual(String(data: dataInt, encoding: .utf8), "42")
        let decodedInt = try decoder.decode(JSONRPCID.self, from: dataInt)
        XCTAssertEqual(decodedInt, idInt)
        
        let idStr = JSONRPCID.string("request-1")
        let dataStr = try encoder.encode(idStr)
        XCTAssertEqual(String(data: dataStr, encoding: .utf8), "\"request-1\"")
        let decodedStr = try decoder.decode(JSONRPCID.self, from: dataStr)
        XCTAssertEqual(decodedStr, idStr)
        
        let idNull = JSONRPCID.null
        let dataNull = try encoder.encode(idNull)
        XCTAssertEqual(String(data: dataNull, encoding: .utf8), "null")
        let decodedNull = try decoder.decode(JSONRPCID.self, from: dataNull)
        XCTAssertEqual(decodedNull, idNull)
    }
    
    func testAnyCodableCodable() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        
        let rawDict: [String: Any] = [
            "bool": true,
            "int": 100,
            "double": 3.14,
            "str": "hello",
            "arr": [1, 2, 3],
            "dict": ["key": "val"]
        ]
        
        let anyCodable = AnyCodable(rawDict)
        let data = try encoder.encode(anyCodable)
        let decoded = try decoder.decode(AnyCodable.self, from: data)
        XCTAssertEqual(decoded, anyCodable)
        
        let valDict = decoded.value as? [String: Any]
        XCTAssertEqual(valDict?["bool"] as? Bool, true)
        XCTAssertEqual(valDict?["int"] as? Int, 100)
        XCTAssertEqual(valDict?["double"] as? Double, 3.14)
        XCTAssertEqual(valDict?["str"] as? String, "hello")
        XCTAssertEqual(valDict?["arr"] as? [Int], [1, 2, 3])
    }
    
    func testJSONRPCMessageDecoding() throws {
        let decoder = JSONDecoder()
        
        let reqJSON = """
        {"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}}
        """
        let msgReq = try decoder.decode(JSONRPCMessage.self, from: reqJSON.data(using: .utf8)!)
        switch msgReq {
        case .request(let req):
            XCTAssertEqual(req.method, "tools/list")
            XCTAssertEqual(req.id, .int(1))
        default:
            XCTFail("Expected request")
        }
        
        let respJSON = """
        {"jsonrpc": "2.0", "id": "response-1", "result": {"success": true}}
        """
        let msgResp = try decoder.decode(JSONRPCMessage.self, from: respJSON.data(using: .utf8)!)
        switch msgResp {
        case .response(let resp):
            XCTAssertEqual(resp.id, .string("response-1"))
            XCTAssertNotNil(resp.result)
        default:
            XCTFail("Expected response")
        }
        
        let notifJSON = """
        {"jsonrpc": "2.0", "method": "notifications/initialized"}
        """
        let msgNotif = try decoder.decode(JSONRPCMessage.self, from: notifJSON.data(using: .utf8)!)
        switch msgNotif {
        case .notification(let notif):
            XCTAssertEqual(notif.method, "notifications/initialized")
        default:
            XCTFail("Expected notification")
        }
    }
    
    func testMCPClientHandshakeAndExecution() async throws {
        print("[Test] Starting testMCPClientHandshakeAndExecution", terminator: "\n"); fflush(nil)
        let transport = MockTransport()
        let client = MCPClient(transport: transport)
        
        await transport.setResponseProvider { message in
            print("[Test] responseProvider called with message: \(message)", terminator: "\n"); fflush(nil)
            if message.contains("initialize") {
                return """
                {"jsonrpc": "2.0", "id": 1, "result": {"protocolVersion": "2024-11-05", "capabilities": {}, "serverInfo": {"name": "MockServer", "version": "1.0.0"}}}
                """
            } else if message.contains("tools") && message.contains("list") {
                return """
                {"jsonrpc": "2.0", "id": 2, "result": {"tools": [{"name": "mock_tool", "description": "Mock Description", "inputSchema": {"type": "object"}}]}}
                """
            } else if message.contains("tools") && message.contains("call") {
                return """
                {"jsonrpc": "2.0", "id": 3, "result": {"content": [{"type": "text", "text": "result_text"}], "isError": false}}
                """
            }
            return nil
        }
        
        print("[Test] Calling client.connect()", terminator: "\n"); fflush(nil)
        try await client.connect()
        print("[Test] client.connect() completed successfully", terminator: "\n"); fflush(nil)
        
        let sentAfterConnect = await transport.messagesSent
        XCTAssertEqual(sentAfterConnect.count, 2)
        XCTAssert(sentAfterConnect[0].contains("initialize"))
        XCTAssert(sentAfterConnect[1].contains("notifications") && sentAfterConnect[1].contains("initialized"))
        
        print("[Test] Calling client.listTools()", terminator: "\n"); fflush(nil)
        let tools = try await client.listTools()
        print("[Test] client.listTools() completed successfully, tool count: \(tools.count)", terminator: "\n"); fflush(nil)
        XCTAssertEqual(tools.count, 1)
        XCTAssertEqual(tools[0].name, "mock_tool")
        XCTAssertEqual(tools[0].description, "Mock Description")
        
        let sentAfterList = await transport.messagesSent
        XCTAssertEqual(sentAfterList.count, 3)
        XCTAssert(sentAfterList[2].contains("tools") && sentAfterList[2].contains("list"))
        
        print("[Test] Calling client.callTool()", terminator: "\n"); fflush(nil)
        let callResult = try await client.callTool(named: "mock_tool", arguments: ["param": .string("value")])
        print("[Test] client.callTool() completed successfully", terminator: "\n"); fflush(nil)
        XCTAssertEqual(callResult.isError, false)
        XCTAssertEqual(callResult.content.count, 1)
        
        let sentAfterCall = await transport.messagesSent
        XCTAssertEqual(sentAfterCall.count, 4)
        XCTAssert(sentAfterCall[3].contains("tools") && sentAfterCall[3].contains("call"))
        
        print("[Test] Calling client.close()", terminator: "\n"); fflush(nil)
        await client.close()
        print("[Test] client.close() completed", terminator: "\n"); fflush(nil)
    }
}
