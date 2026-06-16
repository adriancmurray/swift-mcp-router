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
    /// One reader task per in-flight POST, so a server that keeps its SSE stream
    /// open doesn't block `send`. Cancelled on `close()`.
    private var readers: [Task<Void, Never>] = []

    public init(serverName: String, url: URL, headers: [String: String], session: URLSession? = nil) {
        self.serverName = serverName
        self.endpoint = url
        self.rawHeaders = headers
        // A bounded session by default: a flaky or wedged remote must NOT be able
        // to hang the router forever. `timeoutIntervalForRequest` bounds inactivity
        // between bytes; `timeoutIntervalForResource` bounds a single request total.
        // Tests inject their own session.
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 30
            cfg.timeoutIntervalForResource = 120
            cfg.waitsForConnectivity = false
            self.session = URLSession(configuration: cfg)
        }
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

        // Stream the reply with bytes(for:) rather than data(for:): a Streamable
        // HTTP server may keep its SSE response open after the reply (for
        // server-initiated messages), and data(for:) would block until the
        // connection closes — wedging the router. bytes(for:) returns once the
        // headers arrive; the body is then pumped incrementally.
        let (bytes, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw MCPError.connectionFailed("Non-HTTP response from \(endpoint.absoluteString)")
        }

        // Capture a server-assigned session id (sent on the initialize reply).
        if let sid = http.value(forHTTPHeaderField: "Mcp-Session-Id"), !sid.isEmpty {
            sessionId = sid
        }

        guard (200..<300).contains(http.statusCode) else {
            throw MCPError.connectionFailed("HTTP \(http.statusCode) from \(serverName) (\(endpoint.absoluteString))")
        }

        // 202 Accepted / 204 No Content acknowledge a notification with no reply.
        if http.statusCode == 202 || http.statusCode == 204 { return }

        // Pump the body on a detached reader so `send` returns promptly and a
        // kept-open stream can't block it; the reply flows into the shared
        // AsyncStream and resolves the waiting request. Tracked for cancellation.
        let isSSE = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased().contains("text/event-stream")
        let reader = Task { [weak self] in
            guard let self else { return }
            await self.pump(bytes, isSSE: isSSE)
        }
        readers.append(reader)
        readers.removeAll { $0.isCancelled }
    }

    public func close() async {
        for r in readers { r.cancel() }
        readers.removeAll()
        continuation?.finish()
        continuation = nil
        started = false
    }

    /// Read a response body to completion, yielding each JSON-RPC message into the
    /// shared stream. SSE: emit each event's `data:` payload as it arrives. Plain
    /// JSON: collect the body and emit it once. Errors/cancellation end quietly —
    /// the request's continuation is failed elsewhere if no reply ever comes.
    private func pump(_ bytes: URLSession.AsyncBytes, isSSE: Bool) async {
        do {
            if isSSE {
                var dataLines: [String] = []
                for try await line in bytes.lines {
                    if Task.isCancelled { break }
                    if line.isEmpty {
                        flush(&dataLines)
                    } else if line.hasPrefix("data:") {
                        var p = String(line.dropFirst("data:".count))
                        if p.hasPrefix(" ") { p.removeFirst() }
                        dataLines.append(p)
                    }
                    // ignore comments (`:`) and event:/id:/retry: fields
                }
                flush(&dataLines)
            } else {
                var buf = Data()
                for try await b in bytes {
                    if Task.isCancelled { break }
                    buf.append(b)
                }
                let text = String(decoding: buf, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { continuation?.yield(text.replacingOccurrences(of: "\n", with: " ")) }
            }
        } catch {
            // The request errored or timed out (the bounded session guarantees it
            // eventually does). End the shared stream so MCPClient fails any
            // pending request instead of waiting forever — a wedged remote must
            // surface as an error, never a hang. The orchestrator reaps and can
            // re-spawn the client on the next call.
            continuation?.finish()
        }
    }

    /// Emit one SSE event's accumulated `data:` lines as a single JSON-RPC message.
    private func flush(_ dataLines: inout [String]) {
        guard !dataLines.isEmpty else { return }
        let joined = dataLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        dataLines.removeAll()
        if !joined.isEmpty { continuation?.yield(joined.replacingOccurrences(of: "\n", with: " ")) }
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
