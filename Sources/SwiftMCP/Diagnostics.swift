import Foundation

/// Write a diagnostic line to **stderr**.
///
/// The MCP stdio transport reserves **stdout for JSON-RPC frames only** — the
/// router emits responses via `FileHandle.standardOutput.write`. Anything else
/// on stdout corrupts the protocol stream: a host like Claude or Antigravity
/// parses each stdout line as JSON-RPC and fails with
/// `Unexpected token '…', "[Watcher] …" is not valid JSON`. (Codex happens to
/// skip non-JSON lines, which is why it stayed quiet.)
///
/// So all router logging MUST go to stderr. Use this instead of `print(...)`,
/// which writes to stdout.
public func mcpLog(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}
