import Foundation
import SwiftMCP
import SwiftMCPStore

/// The single decision point for how to reach a configured MCP server: spawn a
/// local child over stdio, or dial a hosted endpoint over Streamable HTTP.
///
/// Every site that needs a transport (`ChildMCPOrchestrator.getClient`,
/// `Operations.harvest`, `Operations` one-shot calls) goes through here, so
/// remote support is a single branch rather than scattered conditionals. To add
/// another transport (e.g. legacy HTTP+SSE) later, extend this one function.
enum TransportFactory {
    static func make(for s: ServerInfo) -> any MCPTransport {
        if let urlString = s.url, !urlString.isEmpty, let url = URL(string: urlString) {
            return HTTPClientTransport(serverName: s.name, url: url, headers: s.headers)
        }
        return StdioTransport(serverName: s.name, command: s.command, args: s.args, env: s.env)
    }
}
