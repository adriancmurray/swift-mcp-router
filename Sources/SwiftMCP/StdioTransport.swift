import Foundation

/// Incremental newline splitter for streamed pipe data.
///
/// FileHandle.readabilityHandler delivers arbitrary-sized chunks that don't
/// align to line boundaries, so we buffer the partial trailing line between
/// callbacks. Thread-safe so it can be captured by the @Sendable handler.
final class LineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private let maxBytes: Int
    private let label: String
    private var overflowed = false

    /// - Parameters:
    ///   - maxBytes: hard cap on an UNTERMINATED line. Beyond it the partial
    ///     line is discarded to bound memory (see `append`).
    ///   - label: prefix for the one-shot overflow warning on stderr.
    init(maxBytes: Int = 16 * 1024 * 1024, label: String = "stdout") {
        self.maxBytes = maxBytes
        self.label = label
    }

    /// Append a chunk and return any complete lines (without trailing \n / \r).
    func append(_ chunk: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(chunk)
        var lines: [String] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer[buffer.startIndex..<nl]
            // drop a trailing \r if present
            let cleaned: Data
            if lineData.last == 0x0D {
                cleaned = lineData.dropLast()
            } else {
                cleaned = lineData
            }
            if let s = String(data: cleaned, encoding: .utf8) {
                lines.append(s)
            }
            buffer.removeSubrange(buffer.startIndex...nl)
        }
        // ponytail ceiling: a still-unterminated line larger than maxBytes is
        // treated as runaway/garbage output and discarded, so a noisy or wedged
        // child can't grow this buffer without bound. The next newline resyncs
        // the stream; a legitimate JSON-RPC frame this large is implausible.
        if buffer.count > maxBytes {
            if !overflowed {
                FileHandle.standardError.write(
                    Data("[\(label)] dropping >\(maxBytes)B unterminated line (runaway output)\n".utf8))
                overflowed = true
            }
            buffer.removeAll(keepingCapacity: false)
        } else if buffer.isEmpty {
            overflowed = false
        }
        return lines
    }

    /// Return and clear any remaining buffered partial line (no newline seen).
    func flush() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard !buffer.isEmpty else { return nil }
        let s = String(data: buffer, encoding: .utf8)
        buffer.removeAll()
        return s
    }
}

/// Transport protocol for MCP communication
public protocol MCPTransport: Actor, Sendable {
    func start() async throws -> AsyncStream<String>
    func send(message: String) async throws
    func close() async
}

/// Stdio-based MCP transport managing a child process
public actor StdioTransport: MCPTransport {
    private let serverName: String
    private let command: String
    private let args: [String]
    private let env: [String: String]
    
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    
    public init(serverName: String, command: String, args: [String], env: [String: String]) {
        self.serverName = serverName
        self.command = command
        self.args = args
        self.env = env
    }
    
    deinit {
        // Safe process teardown
        if let p = process, p.isRunning {
            p.terminate()
        }
    }
    
    /// Start the subprocess and return an AsyncStream of stdout lines
    public func start() async throws -> AsyncStream<String> {
        guard process == nil else {
            throw MCPError.connectionFailed("Transport already started")
        }
        
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        
        // env setup: prefix arguments with command name
        p.arguments = [command] + args
        
        // Merge env variables, resolving any ${vault:NAME} references through
        // Engur's Vault broker (with the user's approval) so secrets are injected
        // here, at spawn, and never stored in plaintext in router_config.json.
        var processEnv = ProcessInfo.processInfo.environment
        for (k, v) in env {
            processEnv[k] = VaultSecretResolver.resolve(v, server: serverName)
        }
        p.environment = processEnv
        
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = stderr
        
        self.stdinPipe = stdin
        self.stdoutPipe = stdout
        self.stderrPipe = stderr
        self.process = p
        
        do {
            try p.run()
        } catch {
            self.process = nil
            self.stdinPipe = nil
            self.stdoutPipe = nil
            self.stderrPipe = nil
            throw MCPError.connectionFailed("Failed to spawn process \(command): \(error.localizedDescription)")
        }
        
        // Monitor stderr via a readabilityHandler. NOTE: we deliberately do NOT
        // use FileHandle.bytes / AsyncBytes here — on macOS that async sequence
        // stalls on pipes after the first read chunk, silently dropping every
        // subsequent line. readabilityHandler reliably pumps all data as it
        // arrives. (This was the root-cause hang: only the first MCP response
        // line was ever delivered.)
        let stderrFileHandle = stderr.fileHandleForReading
        let name = self.serverName
        let stderrBuffer = LineBuffer(label: "\(name) stderr")
        stderrFileHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                // EOF: flush any remainder and detach the handler.
                if let last = stderrBuffer.flush() {
                    let trimmed = last.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { mcpLog("[\(name) stderr] \(trimmed)") }
                }
                handle.readabilityHandler = nil
                return
            }
            for line in stderrBuffer.append(chunk) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { mcpLog("[\(name) stderr] \(trimmed)") }
            }
        }

        // Stream stdout lines via readabilityHandler for the same reason.
        let stdoutFileHandle = stdout.fileHandleForReading
        return AsyncStream<String> { continuation in
            let stdoutBuffer = LineBuffer(label: "\(name) stdout")
            stdoutFileHandle.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    // EOF on the child's stdout.
                    if let last = stdoutBuffer.flush() {
                        continuation.yield(last.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                    handle.readabilityHandler = nil
                    continuation.finish()
                    return
                }
                for line in stdoutBuffer.append(chunk) {
                    continuation.yield(line.trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
        }
    }
    
    /// Write a message string to stdin
    public func send(message: String) async throws {
        guard let p = process, p.isRunning else {
            throw MCPError.processNotRunning
        }
        guard let stdin = stdinPipe else {
            throw MCPError.connectionFailed("Stdin pipe not available")
        }
        
        let line = message + "\n"
        guard let data = line.data(using: .utf8) else {
            throw MCPError.connectionFailed("Failed to encode message to UTF-8")
        }
        
        try stdin.fileHandleForWriting.write(contentsOf: data)
    }
    
    /// Cleanly close standard streams and terminate process
    public func close() async {
        guard let p = process else { return }
        self.process = nil
        
        // Detach readability handlers so they stop firing after teardown.
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe?.fileHandleForReading.readabilityHandler = nil

        // Close stdin to signal EOF to the child process
        try? stdinPipe?.fileHandleForWriting.close()

        if p.isRunning {
            p.terminate() // SIGTERM: ask the child to exit cleanly
            let pid = p.processIdentifier
            // Escalate to SIGKILL if it ignores SIGTERM, then reap — all off the
            // actor so close() never blocks.
            // ponytail ceiling: fixed 2s grace; a child wedged on I/O past that
            // is force-killed rather than leaked.
            DispatchQueue.global().async {
                let deadline = DispatchTime.now() + 2.0
                while p.isRunning && DispatchTime.now() < deadline {
                    usleep(50_000) // 50ms
                }
                if p.isRunning { kill(pid, SIGKILL) }
                p.waitUntilExit()
            }
        }
        
        self.stdinPipe = nil
        self.stdoutPipe = nil
        self.stderrPipe = nil
    }
}
