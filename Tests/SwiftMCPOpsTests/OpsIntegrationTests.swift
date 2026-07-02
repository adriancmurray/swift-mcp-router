import XCTest
import SwiftMCP
import SwiftMCPStore
@testable import SwiftMCPOps

/// Real end-to-end integration tests for the native Swift MCP engine.
///
/// These exercise the ACTUAL stdio transport + JSON-RPC client against a real
/// MCP server child process (spawn -> initialize handshake -> tools/list ->
/// tools/call). No mocks: if these pass, the native engine genuinely talks MCP
/// over stdio.
///
/// Primary target is the well-known reference server
/// `npx -y @modelcontextprotocol/server-everything` (tool `echo`). If that
/// cannot be spawned in this environment (no npx / no network), the test falls
/// back to the local mock server fixture and records which one was used.
final class OpsIntegrationTests: XCTestCase {

    // Optional local stdio MCP server used only as a fallback when the
    // `everything` reference server can't be spawned (no npx / no network).
    // Set MOCK_MCP_SERVER_PATH to a local server entrypoint to enable it;
    // unset (the default) means the test relies on the reference server alone.
    static let mockServerPath = ProcessInfo.processInfo.environment["MOCK_MCP_SERVER_PATH"]

    private var tempDirectoryURL: URL!
    private var store: StoreManager!
    private var ops: Operations!

    override func setUp() {
        super.setUp()
        let uuid = UUID().uuidString
        tempDirectoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ops-integration-\(uuid)")
        try? FileManager.default.createDirectory(at: tempDirectoryURL, withIntermediateDirectories: true)
        // Drive the store via an explicit rootURL acting as a temp AGENT_HOME.
        store = StoreManager(rootURL: tempDirectoryURL)
        ops = Operations(store: store)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDirectoryURL)
        super.tearDown()
    }

    // MARK: - Server registration helpers

    /// Register the `everything` reference server. Returns (serverName, toolName, message, expectedSubstring).
    private func registerEverything() throws {
        let entry = ServerEntry(
            command: "npx",
            args: ["-y", "@modelcontextprotocol/server-everything"],
            env: nil,
            disabled: false
        )
        try store.addServer(name: "everything", entry: entry)
    }

    private func registerMock() throws {
        guard let mockPath = OpsIntegrationTests.mockServerPath else {
            throw XCTSkip("MOCK_MCP_SERVER_PATH not set; skipping mock fallback")
        }
        let entry = ServerEntry(
            command: "npx",
            args: ["-y", "tsx", mockPath],
            env: nil,
            disabled: false
        )
        try store.addServer(name: "mock", entry: entry)
    }

    // MARK: - The real end-to-end test

    func testRealServerHarvestAndToolCallEndToEnd() async throws {
        try store.ensureScaffold()

        // Per-operation timeouts kept tight so a hang fails fast instead of
        // blocking the whole suite. npx cold-start (download) can be slow on a
        // first run, so allow generous-but-bounded windows.
        let harvestBudgetMs = 90_000

        struct Candidate: Sendable {
            let name: String
            let toolName: String         // original MCP tool name
            let argKey: String           // argument key the tool expects
            let message: String
            let expectedSubstring: String // substring the returned text must contain
        }

        let everything = Candidate(
            name: "everything",
            toolName: "echo",
            argKey: "message",
            message: "hello-native-\(UUID().uuidString.prefix(8))",
            expectedSubstring: "hello-native"
        )
        let mock = Candidate(
            name: "mock",
            toolName: "echo",
            argKey: "text",
            message: "hello-mock-\(UUID().uuidString.prefix(8))",
            expectedSubstring: "hello-mock"
        )

        // Try the everything reference server first; fall back to the mock
        // only when one was configured via MOCK_MCP_SERVER_PATH.
        var usedCandidate: Candidate?
        var harvestToolCount = 0
        var lastError: String = ""

        var candidates: [Candidate] = [everything]
        if OpsIntegrationTests.mockServerPath != nil { candidates.append(mock) }

        let ops = self.ops!
        for candidate in candidates {
            // Clean any prior registration from a failed attempt.
            try? store.removeServer(name: candidate.name)
            if candidate.name == "everything" {
                try registerEverything()
            } else {
                try registerMock()
            }

            do {
                let serverName = candidate.name
                let results = try await withTimeout(ms: harvestBudgetMs) {
                    try await ops.harvest(serverName: serverName)
                }
                guard let r = results.first else {
                    lastError = "\(candidate.name): harvest returned no result"
                    continue
                }
                if r.ok && r.toolCount > 0 {
                    usedCandidate = candidate
                    harvestToolCount = r.toolCount
                    break
                } else {
                    lastError = "\(candidate.name): harvest not ok (ok=\(r.ok), tools=\(r.toolCount), err=\(r.error ?? "nil"))"
                }
            } catch {
                lastError = "\(candidate.name): harvest threw/timed out: \(error)"
            }
        }

        guard let candidate = usedCandidate else {
            XCTFail("Neither the 'everything' reference server nor the mock fallback could be harvested. Last error: \(lastError)")
            return
        }

        print("[IntegrationTest] Using server: \(candidate.name) (toolCount=\(harvestToolCount))")

        // --- Assert harvest cached real schemas to disk ---
        XCTAssertGreaterThan(harvestToolCount, 0, "harvest should discover at least one tool")

        let schemaDir = store.schemaDirURL(for: candidate.name)
        let schemaFiles = (try? FileManager.default.contentsOfDirectory(at: schemaDir, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "json" } ?? []
        XCTAssertFalse(schemaFiles.isEmpty, "harvest should have written tool schema JSON files to disk")

        // The harvested tool we intend to call should be present on disk.
        let indexable = store.listIndexableTools().filter { $0.serverName == candidate.name }
        XCTAssertTrue(indexable.contains { $0.name == candidate.toolName },
                      "expected harvested tool '\(candidate.toolName)' to be indexable; got \(indexable.map { $0.name })")

        // --- Call a tool end-to-end through Operations.toolCall ---
        let prefixed = "\(candidate.name)__\(candidate.toolName)"
        let args: [String: AnyCodable] = [candidate.argKey: .string(candidate.message)]

        let callResult: MCPCallToolResult = try await withTimeout(ms: 90_000) {
            try await ops.toolCall(
                prefixedName: prefixed,
                argsObject: args,
                namespace: nil,
                timeoutMs: 60_000
            )
        }

        XCTAssertNotEqual(callResult.isError, true, "tool call reported an error result")
        XCTAssertFalse(callResult.content.isEmpty, "tool call returned empty content")

        // Extract the returned text from the first text content block and
        // assert it reflects what we sent.
        let returnedText = extractText(from: callResult)
        print("[IntegrationTest] \(prefixed) returned: \(returnedText ?? "<none>")")
        XCTAssertNotNil(returnedText, "could not extract text from tool result content: \(callResult.content)")
        XCTAssertTrue(returnedText?.contains(candidate.expectedSubstring) ?? false,
                      "returned text '\(returnedText ?? "")' should contain sent message substring '\(candidate.expectedSubstring)'")

        // --- Assert usage was recorded for the prefixed name ---
        let usage = store.readUsage()
        XCTAssertEqual(usage[prefixed], 1, "toolCall should record one usage tick for \(prefixed)")

        // --- Drive the REAL router response-building over the REAL result and
        //     assert the live returned text survives the router's own encoder.
        let routerResult = RouterMiddleware.toolCallResult(callResult)
        let encoded = try JSONEncoder().encode(routerResult)
        let encodedStr = String(data: encoded, encoding: .utf8)!
        XCTAssertTrue(encodedStr.contains(candidate.expectedSubstring),
                      "router-encoded result lost the live returned text: \(encodedStr)")
        XCTAssertFalse(encodedStr.contains("[null]"), "router-encoded result nulled content: \(encodedStr)")
        XCTAssertFalse(encodedStr.contains("\"isError\":null"),
                       "router-encoded result must never emit isError:null: \(encodedStr)")

        // --- logCall against the real store writes a shaped line.
        RouterMiddleware.logCall(tool: prefixed, ok: callResult.isError != true, store: store)
        let logURL = RouterMiddleware.routerLogURL(store: store)
        let logLine = try String(contentsOf: logURL, encoding: .utf8)
            .split(separator: "\n").map(String.init).last!
        let logObj = try JSONSerialization.jsonObject(with: Data(logLine.utf8)) as! [String: Any]
        XCTAssertEqual(logObj["tool"] as? String, prefixed)
        XCTAssertEqual(logObj["status"] as? String, "ok")
    }

    // MARK: - Router response-building regression (Bug 1: nulled content)

    /// Drives the SAME response-building path main.swift uses
    /// (`RouterMiddleware.toolCallResult`) against a representative
    /// `MCPCallToolResult` and asserts the real text SURVIVES once encoded to
    /// JSON. This FAILS against the old `AnyCodable([... "content": content ...])`
    /// code, which collapsed each already-AnyCodable content block to null.
    func testToolCallResultPreservesContentAndIsError() throws {
        let sent = "roundtrip-OK-\(UUID().uuidString.prefix(8))"
        let callResult = MCPCallToolResult(
            content: [
                .dictionary(["type": .string("text"), "text": .string("Echo: \(sent)")])
            ],
            isError: nil
        )

        let result = RouterMiddleware.toolCallResult(callResult)

        // Structural assertions: content[0].text survives, and an absent child
        // `isError` resolves to the boolean `false` — NEVER JSON null. A
        // present-but-null `isError` fails strict MCP client validation
        // ("expected boolean, received null"), making agents see a spurious
        // error on success (Bug: cosmetic-but-confusing response envelope).
        guard case .dictionary(let dict) = result,
              case .array(let content)? = dict["content"],
              case .dictionary(let block0)? = content.first,
              case .string(let text)? = block0["text"] else {
            return XCTFail("response structure collapsed: \(result)")
        }
        XCTAssertEqual(text, "Echo: \(sent)", "content text must survive the router encoder")
        XCTAssertEqual(dict["isError"], AnyCodable.bool(false), "absent isError must default to the boolean false, not null")

        // Wire-level assertion: the encoded JSON contains the real text, no
        // null content block, and never a null isError (the exact symptom).
        let data = try JSONEncoder().encode(result)
        let json = String(data: data, encoding: .utf8)!
        XCTAssertTrue(json.contains("Echo: \(sent)"), "encoded JSON lost the real text: \(json)")
        XCTAssertFalse(json.contains("[null]"), "encoded JSON contains a nulled content block: \(json)")
        XCTAssertFalse(json.contains("\"isError\":null"), "encoded JSON must never emit isError:null: \(json)")

        // isError = true must encode as a real bool, not null.
        let errResult = RouterMiddleware.toolCallResult(
            MCPCallToolResult(content: [.dictionary(["type": .string("text"), "text": .string("boom")])], isError: true)
        )
        guard case .dictionary(let errDict) = errResult else { return XCTFail("not a dict") }
        XCTAssertEqual(errDict["isError"], AnyCodable.bool(true), "isError:true must be preserved as a bool")
    }

    // MARK: - logCall middleware (Bug 2: observability)

    /// `RouterMiddleware.logCall` must append one well-shaped JSON line to
    /// `<AGENT_HOME>/logs/router.log`, creating the logs dir, mirroring the TS
    /// router's `{ ts, tool, status, error? }` shape.
    func testLogCallWritesShapedLine() throws {
        RouterMiddleware.logCall(tool: "everything__echo", ok: true, store: store)
        RouterMiddleware.logCall(tool: "everything__echo", ok: false, error: "kaboom", store: store)

        let logURL = RouterMiddleware.routerLogURL(store: store)
        XCTAssertTrue(FileManager.default.fileExists(atPath: logURL.path), "router.log should exist")

        let lines = try String(contentsOf: logURL, encoding: .utf8)
            .split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 2, "expected exactly two log lines")

        // Line 1: success, no error field.
        let ok = try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as! [String: Any]
        XCTAssertEqual(ok["tool"] as? String, "everything__echo")
        XCTAssertEqual(ok["status"] as? String, "ok")
        XCTAssertNil(ok["error"], "success line must not carry an error field")
        XCTAssertNotNil(ok["ts"] as? String, "ts must be present (iso8601)")

        // Line 2: failure, with error field.
        let err = try JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as! [String: Any]
        XCTAssertEqual(err["status"] as? String, "error")
        XCTAssertEqual(err["error"] as? String, "kaboom")
    }

    // MARK: - Focused JSON-RPC round-trip unit test (previously untested)

    func testJSONRPCEncodeDecodeRoundTrip() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        // Request round-trip (encode -> bytes -> decode as generic message).
        let req = JSONRPCRequest(
            id: .int(7),
            method: "tools/call",
            params: ["name": .string("echo"), "arguments": .dictionary(["message": .string("hi")])]
        )
        let reqData = try encoder.encode(req)
        let reqMsg = try decoder.decode(JSONRPCMessage.self, from: reqData)
        guard case .request(let decodedReq) = reqMsg else {
            return XCTFail("expected request, got \(reqMsg)")
        }
        XCTAssertEqual(decodedReq.id, .int(7))
        XCTAssertEqual(decodedReq.method, "tools/call")
        XCTAssertEqual(decodedReq.params?["name"], .string("echo"))
        // jsonrpc version literal must be present in the wire form.
        XCTAssertTrue(String(data: reqData, encoding: .utf8)!.contains("\"2.0\""))

        // Response round-trip (success).
        let resp = JSONRPCResponse(
            id: .string("abc"),
            result: .dictionary(["content": .array([.dictionary(["type": .string("text"), "text": .string("ok")])])]),
            error: nil
        )
        let respData = try encoder.encode(resp)
        let respMsg = try decoder.decode(JSONRPCMessage.self, from: respData)
        guard case .response(let decodedResp) = respMsg else {
            return XCTFail("expected response, got \(respMsg)")
        }
        XCTAssertEqual(decodedResp.id, .string("abc"))
        XCTAssertNotNil(decodedResp.result)
        XCTAssertNil(decodedResp.error)

        // Response round-trip (error path).
        let errResp = JSONRPCResponse(
            id: .int(9),
            result: nil,
            error: JSONRPCError(code: -32601, message: "Method not found", data: .string("detail"))
        )
        let errData = try encoder.encode(errResp)
        let errMsg = try decoder.decode(JSONRPCMessage.self, from: errData)
        guard case .response(let decodedErr) = errMsg else {
            return XCTFail("expected error response, got \(errMsg)")
        }
        XCTAssertEqual(decodedErr.error?.code, -32601)
        XCTAssertEqual(decodedErr.error?.message, "Method not found")

        // Notification round-trip (no id).
        let notif = JSONRPCNotification(method: "notifications/initialized", params: nil)
        let notifData = try encoder.encode(notif)
        let notifMsg = try decoder.decode(JSONRPCMessage.self, from: notifData)
        guard case .notification(let decodedNotif) = notifMsg else {
            return XCTFail("expected notification, got \(notifMsg)")
        }
        XCTAssertEqual(decodedNotif.method, "notifications/initialized")
        // A notification must NOT carry an id on the wire.
        XCTAssertFalse(String(data: notifData, encoding: .utf8)!.contains("\"id\""))
    }

    // MARK: - Helpers

    /// Pull the first `text` field out of an MCP tool-call result's content array.
    private func extractText(from result: MCPCallToolResult) -> String? {
        for block in result.content {
            if case .dictionary(let dict) = block, case .string(let text)? = dict["text"] {
                return text
            }
        }
        return nil
    }

    /// Run an async operation with a hard timeout so a hung subprocess fails the
    /// test fast rather than blocking the whole suite forever.
    private func withTimeout<T: Sendable>(
        ms: Int,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
                throw MCPError.timeout("operation exceeded \(ms)ms")
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }
}
