import Foundation
import SwiftMCP
import SwiftMCPStore

/// Router-level helpers shared by the executable, factored out so they can be
/// unit-tested without driving the full stdio main loop.
///
/// Two concerns live here, mirroring the TS router's middleware seam
/// (`src/router/middleware.ts`):
///   1. `toolCallResult` — build the MCP `tools/call` result payload from an
///      `MCPCallToolResult` using the AnyCodable enum cases DIRECTLY, so the
///      already-`[AnyCodable]` content survives the router's own encoder.
///   2. `logCall` — append one JSON line per execute_tool to
///      `<AGENT_HOME>/logs/router.log`. Fail-soft: never throws.
public enum RouterMiddleware {

    /// Build the JSON-RPC `result` for a tool call.
    ///
    /// IMPORTANT: `result.content` is already `[AnyCodable]`. Wrapping it via
    /// `AnyCodable(_ : Any?)` would re-wrap each element as an `AnyCodable`
    /// value that matches none of the `Any`-initializer branches and collapse
    /// to `.null`. We therefore construct the dictionary out of enum cases
    /// directly so the real content is preserved.
    ///
    /// `isError` is ALWAYS a real boolean: the child's value when it reported
    /// one, otherwise `false` (the spec default for the optional
    /// `CallToolResult.isError`). It must NEVER be JSON `null` — a present-but-
    /// null `isError` fails strict MCP client schema validation (`expected
    /// boolean, received null`) and makes agents see a spurious error on a
    /// successful call. Children that omit `isError` (spec-legal) decode to
    /// `nil` here; we resolve that to `false` so the envelope is always valid.
    public static func toolCallResult(_ result: MCPCallToolResult) -> AnyCodable {
        return .dictionary([
            "content": .array(result.content),
            "isError": .bool(result.isError ?? false),
        ])
    }

    /// Path to the router log under the given store's AGENT_HOME root.
    public static func routerLogURL(store: StoreManager) -> URL {
        store.rootURL
            .appendingPathComponent("logs")
            .appendingPathComponent("router.log")
    }

    /// Append one JSON line describing a tool execution to `router.log`.
    ///
    /// Shape mirrors the TS `logCall` middleware exactly:
    ///   `{ "ts": <iso8601>, "tool": "<server__tool>", "status": "ok"|"error" }`
    /// with an optional `"error": "<msg>"` field only on failure.
    ///
    /// Fail-soft: any IO/serialization failure is swallowed so logging can
    /// never break or delay a tool call.
    public static func logCall(tool: String, ok: Bool, error: String? = nil, store: StoreManager) {
        let logURL = routerLogURL(store: store)
        do {
            try FileManager.default.createDirectory(
                at: logURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

            // Build the object with explicit key order matching the TS router.
            var obj: [(String, Any)] = [
                ("ts", iso.string(from: Date())),
                ("tool", tool),
                ("status", ok ? "ok" : "error"),
            ]
            if let error = error, !error.isEmpty {
                obj.append(("error", error))
            }
            // JSONSerialization on an ordered dictionary is unavailable, so emit
            // the line manually to preserve TS field ordering. Values are
            // escaped via JSONSerialization on each string.
            let parts = try obj.map { key, value -> String in
                let valData = try JSONSerialization.data(withJSONObject: [value], options: [])
                // strip the surrounding [ ] from the single-element array
                let valStr = String(data: valData, encoding: .utf8)!
                    .dropFirst().dropLast()
                let keyData = try JSONSerialization.data(withJSONObject: [key], options: [])
                let keyStr = String(data: keyData, encoding: .utf8)!
                    .dropFirst().dropLast()
                return "\(keyStr):\(valStr)"
            }
            let line = "{" + parts.joined(separator: ",") + "}\n"

            guard let data = line.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: logURL) {
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                // File does not exist yet — create it with the first line.
                try data.write(to: logURL, options: .atomic)
            }
        } catch {
            // never throw from logging
        }
    }
}
