import XCTest
@testable import SwiftMCP

/// LIVE network smoke test (temporary): drives MCPClient over HTTPClientTransport
/// against a real public Streamable HTTP MCP server, proving the transport works
/// end-to-end on the wire (initialize handshake + tools/list over SSE). Not part
/// of the committed suite — run ad hoc with --filter, then delete.
final class LiveHTTPSmokeTests: XCTestCase {
    func testDeepWikiInitializeAndListTools() async throws {
        let url = URL(string: "https://mcp.deepwiki.com/mcp")!
        let transport = HTTPClientTransport(serverName: "deepwiki", url: url, headers: [:])
        let client = MCPClient(transport: transport, clientName: "engur-smoke", clientVersion: "1.0")

        try await client.connect()
        let tools = try await client.listTools()
        print("[smoke] deepwiki connected — \(tools.count) tools: \(tools.map(\.name))")
        XCTAssertFalse(tools.isEmpty, "expected at least one tool from the live server")
        await client.close()
    }
}
