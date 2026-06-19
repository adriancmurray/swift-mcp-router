import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Minimal client for Engur's Vault broker (the `swift-vault-broker` service).
///
/// Reimplements the broker's tiny newline-JSON wire contract inline so the router
/// takes NO dependency on that package — both sides just agree on the shape.
/// Connects to the `0600` Unix-domain socket, asks for one secret, and returns
/// the value, or nil for anything else (denied / absent / no broker running /
/// timeout) so the caller leaves the `${vault:…}` placeholder visible.
enum VaultBrokerClient {
    /// Socket path, matching the broker's default:
    /// `$AGENT_HOME/vault-broker.sock`, else `~/.agent/vault-broker.sock`.
    static func socketPath() -> String {
        let env = ProcessInfo.processInfo.environment["AGENT_HOME"]
        let home = (env?.isEmpty == false ? env! : (NSHomeDirectory() as NSString).appendingPathComponent(".agent"))
        return (home as NSString).appendingPathComponent("vault-broker.sock")
    }

    /// Resolve one secret by name. `server` is forwarded so the broker's approval
    /// prompt can name the requester.
    ///
    /// `command` and `cwd` are OPTIONAL agent-injection fields (see vault_inject):
    /// when `command` is non-nil the broker treats this as an agent-chosen command,
    /// shows the command in the consent UI, and scopes the grant to
    /// `(command, secret)` instead of `(server, secret)`. Omitting both keeps
    /// today's `(server, secret)` behavior — old callers are unaffected.
    ///
    /// Blocks up to `timeout` (the broker may be waiting on the user); returns nil
    /// on timeout/denial/absence/error.
    static func resolve(name: String, server: String?, command: String? = nil, cwd: String? = nil, timeout: TimeInterval = 120) -> String? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        // recv timeout so a never-answering broker can't hang the spawn forever.
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        guard connectUnix(fd, path: socketPath()) else { return nil }

        var request: [String: Any] = ["op": "resolve", "name": name]
        if let server, !server.isEmpty { request["server"] = server }
        // Agent-injection fields (vault_inject): present `command` ⇒ command-scoped
        // consent on the broker side. Omitted entirely when nil/empty so the wire
        // shape is byte-identical to a normal resolve for existing callers.
        if let command, !command.isEmpty { request["command"] = command }
        if let cwd, !cwd.isEmpty { request["cwd"] = cwd }
        guard let body = try? JSONSerialization.data(withJSONObject: request),
              writeAll(fd, body + Data([0x0A])) else { return nil }

        guard let line = readLine(fd),
              let parsed = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              parsed["status"] as? String == "ok" else { return nil }
        return parsed["value"] as? String
    }

    // MARK: - Socket plumbing (mirrors the broker's SocketIO/UnixSocket)

    private static func connectUnix(_ fd: Int32, path: String) -> Bool {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        let bytes = Array(path.utf8)
        guard bytes.count < capacity else { return false }
        withUnsafeMutablePointer(to: &addr.sun_path) { p in
            p.withMemoryRebound(to: UInt8.self, capacity: capacity) { dst in
                for i in 0..<bytes.count { dst[i] = bytes[i] }
                dst[bytes.count] = 0
            }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &addr) { ap in
            ap.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, len) }
        }
        return result == 0
    }

    private static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            var off = 0
            while off < data.count {
                let n = write(fd, base + off, data.count - off)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
    }

    private static func readLine(_ fd: Int32, maxBytes: Int = 64 * 1024) -> Data? {
        var buf = Data()
        var byte: UInt8 = 0
        while buf.count < maxBytes {
            let n = read(fd, &byte, 1)
            if n <= 0 { return buf.isEmpty ? nil : buf } // EOF / timeout / error
            if byte == 0x0A { return buf }
            buf.append(byte)
        }
        return buf
    }
}
