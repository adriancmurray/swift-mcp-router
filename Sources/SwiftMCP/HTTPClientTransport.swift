import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// MCP transport over **Streamable HTTP** — the current remote MCP transport.
///
/// Each outbound JSON-RPC message is an HTTP `POST` to a single endpoint. The
/// server replies either with a single `application/json` body or a short
/// `text/event-stream` carrying one or more JSON-RPC messages and then closing.
/// We bridge those reply messages into the same `AsyncStream<String>` line
/// model `StdioTransport` produces, so `MCPClient` is byte-for-byte unchanged
/// and doesn't know whether it's talking to a local process or a hosted server.
///
/// It conforms to `MCPTransport`, so it slots in anywhere `StdioTransport` does
/// (see `TransportFactory`). Auth headers may contain `${vault:NAME}`
/// references; they're resolved through the Vault broker at `start()` — exactly
/// like stdio env values — so a hosted-server token is injected per request and
/// never stored in plaintext in router_config.json.
///
/// ponytail ceiling: implements the single-endpoint Streamable HTTP transport
/// (spec rev 2025-03-26+) for request/response servers. NOT wired (clean future
/// slots): the legacy two-endpoint HTTP+SSE transport, and the optional
/// standalone `GET` stream for server-initiated requests (`openServerStream`).
/// A server that holds its SSE stream open instead of closing after the reply
/// would block `send` — request/response hosted servers (the registry norm)
/// don't.
public actor HTTPClientTransport: MCPTransport {
    private let serverName: String
    private let endpoint: URL
    private let rawHeaders: [String: String]
    private let session: URLSession

    private var resolvedHeaders: [String: String] = [:]
    /// Server-assigned session id (`Mcp-Session-Id`), captured from the
    /// initialize reply and echoed on every subsequent request.
    private var sessionId: String?
    private var continuation: AsyncStream<String>.Continuation?
    private var started = false

    public init(serverName: String, url: URL, headers: [String: String], session: URLSession = .shared) {
        self.serverName = serverName
        self.endpoint = url
        self.rawHeaders = headers
        self.session = session
    }

    public func start() async throws -> AsyncStream<String> {
        guard !started else {
            throw MCPError.connectionFailed("Transport already started")
        }
        started = true

        // Resolve ${vault:NAME} in header values once, at connect (with the
        // user's approval), mirroring StdioTransport's env resolution. The token
        // is held only in this actor for the life of the connection.
        var resolved: [String: String] = [:]
        for (k, v) in rawHeaders {
            resolved[k] = VaultSecretResolver.resolve(v, server: serverName)
        }
        self.resolvedHeaders = resolved

        // No persistent connection to open for request/response Streamable HTTP:
        // hand back the stream; replies flow into it from `send`.
        var cont: AsyncStream<String>.Continuation!
        let stream = AsyncStream<String> { cont = $0 }
        self.continuation = cont
        return stream
    }

    public func send(message: String) async throws {
        guard started else {
            throw MCPError.connectionFailed("Transport not started")
        }

        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Accept BOTH so the server may answer with a single JSON body or stream.
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let sid = sessionId { req.setValue(sid, forHTTPHeaderField: "Mcp-Session-Id") }
        // Caller-supplied (vault-resolved) headers last so auth can't be clobbered.
        for (k, v) in resolvedHeaders { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = Data(message.utf8)

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw MCPError.connectionFailed("Non-HTTP response from \(endpoint.absoluteString)")
        }

        // Capture a server-assigned session id (sent on the initialize reply).
        if let sid = http.value(forHTTPHeaderField: "Mcp-Session-Id"), !sid.isEmpty {
            sessionId = sid
        }

        guard (200..<300).contains(http.statusCode) else {
            let body = String(decoding: data, as: UTF8.self).prefix(200)
            throw MCPError.connectionFailed("HTTP \(http.statusCode) from \(serverName) (\(endpoint.absoluteString)): \(body)")
        }

        // 202 Accepted (or an empty body) acknowledges a notification/response
        // with nothing to deliver back to the client.
        if http.statusCode == 202 || data.isEmpty { return }

        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        for line in HTTPClientTransport.decodeMessages(data: data, contentType: contentType) {
            continuation?.yield(line)
        }
    }

    public func close() async {
        continuation?.finish()
        continuation = nil
        started = false
    }

    // MARK: - Pure reply parsing (unit-testable, no network)

    /// Turn an HTTP reply body into zero or more single-line JSON-RPC message
    /// strings for `MCPClient`'s line-delimited reader. Handles both a single
    /// JSON body and a `text/event-stream`. Pure + static so it's testable
    /// without a server.
    static func decodeMessages(data: Data, contentType: String) -> [String] {
        if contentType.contains("text/event-stream") {
            return parseSSE(String(decoding: data, as: UTF8.self))
        }
        // Single JSON body. Collapse formatting newlines to spaces so a
        // pretty-printed reply survives the line-delimited stream. (JSON escapes
        // any in-string newline as \n, so no real 0x0A appears inside tokens.)
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        return [text.replacingOccurrences(of: "\n", with: " ")]
    }

    /// Extract the `data:` payloads from an SSE stream, one entry per event.
    /// Per the SSE spec, multiple `data:` lines in one event join with newlines;
    /// `:` comment lines and `event:`/`id:`/`retry:` fields are ignored — we only
    /// carry the JSON-RPC message payloads.
    static func parseSSE(_ body: String) -> [String] {
        var events: [String] = []
        var current: [String] = []

        func flush() {
            guard !current.isEmpty else { return }
            let joined = current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty { events.append(joined.replacingOccurrences(of: "\n", with: " ")) }
            current.removeAll()
        }

        for raw in body.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : String(raw)
            if line.isEmpty { flush(); continue }       // blank line = event boundary
            if line.hasPrefix(":") { continue }          // comment
            if line.hasPrefix("data:") {
                var payload = String(line.dropFirst("data:".count))
                if payload.hasPrefix(" ") { payload.removeFirst() }
                current.append(payload)
            }
            // event:/id:/retry: and other fields are not message payloads.
        }
        flush()
        return events
    }
}
