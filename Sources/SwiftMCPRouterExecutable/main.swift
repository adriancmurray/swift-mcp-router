import Foundation
import SwiftMCP
import SwiftMCPStore
import SwiftMCPOps
import Darwin

// MARK: - Configuration Parsing

var namespace: String? = nil
var idleMs: Int = 120_000

var cliArgs = CommandLine.arguments.dropFirst()
while !cliArgs.isEmpty {
    let arg = cliArgs.removeFirst()
    if arg == "--namespace", !cliArgs.isEmpty {
        namespace = cliArgs.removeFirst()
    } else if arg.hasPrefix("--namespace=") {
        namespace = String(arg.dropFirst("--namespace=".count))
    } else if arg == "--idle", !cliArgs.isEmpty {
        if let val = Int(cliArgs.removeFirst()) {
            idleMs = val
        }
    } else if arg.hasPrefix("--idle=") {
        if let val = Int(String(arg.dropFirst("--idle=".count))) {
            idleMs = val
        }
    }
}

if namespace == nil {
    if let envNamespace = ProcessInfo.processInfo.environment["AGENT_NAMESPACE"], !envNamespace.trimmingCharacters(in: .whitespaces).isEmpty {
        namespace = envNamespace.trimmingCharacters(in: .whitespaces)
    }
}

if let envIdle = ProcessInfo.processInfo.environment["AGENT_IDLE_MS"], let val = Int(envIdle) {
    idleMs = val
}

// MARK: - Logging and Communication Helpers

func logErr(_ msg: String) {
    if let data = (msg + "\n").data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

func sendResponse(id: JSONRPCID, result: AnyCodable?, error: JSONRPCError?) {
    let resp = JSONRPCResponse(id: id, result: result, error: error)
    if let data = try? JSONEncoder().encode(resp),
       let str = String(data: data, encoding: .utf8) {
        let line = str + "\n"
        if let lineData = line.data(using: .utf8) {
            FileHandle.standardOutput.write(lineData)
            fflush(stdout)
        }
    }
}

func sendNotification(method: String, params: [String: AnyCodable]?) {
    let notif = JSONRPCNotification(method: method, params: params)
    if let data = try? JSONEncoder().encode(notif),
       let str = String(data: data, encoding: .utf8) {
        let line = str + "\n"
        if let lineData = line.data(using: .utf8) {
            FileHandle.standardOutput.write(lineData)
            fflush(stdout)
        }
    }
}

func textResult(text: String) -> AnyCodable {
    return AnyCodable([
        "content": [
            [
                "type": "text",
                "text": text
            ]
        ]
    ])
}

/// Render one `list_servers` line with an explicit discovery state + actionable
/// reason, so an agent never has to guess what "[active] (cold) — 0 tools" means.
/// e.g. `- **Figma MCP Server** [NEEDS_AUTH] — 401 from https://mcp.figma.com/mcp`
func formatServerLine(_ s: ServerListInfo) -> String {
    let warmth = s.warm ? "warm" : "cold"
    let activeTag = s.active ? "active" : "released"
    // Prefer the captured error as the reason; otherwise an action-oriented hint.
    let reason: String
    switch s.state {
    case .available:
        reason = s.description
    case .needsActivation:
        reason = "not warmed yet — call use_server(\"\(s.name)\") or search_tools to activate"
    case .needsAuth:
        reason = s.error ?? "missing credential — grant the required secret in the Vault, then use_server"
    case .failed:
        reason = "connect/harvest failed: \(s.error ?? "unknown error")"
    case .emptyByDesign:
        reason = "connected but exposes no tools"
    }
    return "- **\(s.name)** [\(s.state.rawValue)] (\(activeTag), \(warmth)) — \(reason)"
}

// MARK: - Local Tool Definitions

let ROUTER_TOOLS = [
    ClientTool(
        name: "search_tools",
        description: "Search the catalog of available child tools by natural-language intent. Served entirely from cache — no child servers spawn. Returns matched tool names, descriptions, and parameter schemas. Use this first, then execute_tool to run one.",
        inputSchema: AnyCodable([
            "type": "object",
            "properties": [
                "query": [
                    "type": "string",
                    "description": "The action you want to perform (e.g. 'render in blender', 'list cloudflare workers')."
                ],
                "limit": [
                    "type": "number",
                    "description": "Maximum number of tools to return (default 5)."
                ]
            ],
            "required": ["query"]
        ] as [String: Any])
    ),
    ClientTool(
        name: "execute_tool",
        description: "Execute a child tool by its prefixed name '<server>__<tool>' (found via search_tools). The router lazily spawns the owning child server on demand and keeps it warm. Provide the arguments object matching the tool's schema.",
        inputSchema: AnyCodable([
            "type": "object",
            "properties": [
                "name": [
                    "type": "string",
                    "description": "Prefixed tool name, e.g. 'blender__execute_blender_code'."
                ],
                "arguments": [
                    "type": "object",
                    "description": "Argument object matching the tool's parameter schema."
                ]
            ],
            "required": ["name", "arguments"]
        ] as [String: Any])
    ),
    ClientTool(
        name: "list_servers",
        description: "List the child MCP servers this router can reach (name, one-line description, whether active in this session, whether currently warm, and cached tool count). No full tool schemas — keep the surface flat.",
        inputSchema: AnyCodable([
            "type": "object",
            "properties": [:]
        ] as [String: Any])
    ),
    ClientTool(
        name: "use_server",
        description: "Explicitly pull a child server's toolset into this session: marks it active and warms it now. If it has no cached schema, the router harvests it on the fly so its tools become searchable. Returns the server's tool names.",
        inputSchema: AnyCodable([
            "type": "object",
            "properties": [
                "name": [
                    "type": "string",
                    "description": "Server name to activate."
                ]
            ],
            "required": ["name"]
        ] as [String: Any])
    ),
    ClientTool(
        name: "release_server",
        description: "Drop a child server from this session: removes it from the active set (this process only - the shared config is untouched) and reaps its warm child. Its tools stop appearing in search and can't be executed until use_server re-adds it.",
        inputSchema: AnyCodable([
            "type": "object",
            "properties": [
                "name": [
                    "type": "string",
                    "description": "Server name to release."
                ]
            ],
            "required": ["name"]
        ] as [String: Any])
    ),
    ClientTool(
        name: "list_skills",
        description: "List the skills available through Agent Studio (name + one-line description). Use read_skill to load a skill's full instructions.",
        inputSchema: AnyCodable([
            "type": "object",
            "properties": [:]
        ] as [String: Any])
    ),
    ClientTool(
        name: "read_skill",
        description: "Load the full instructions for a skill by slug (from list_skills/search_skills). Call this when a task matches a skill before proceeding.",
        inputSchema: AnyCodable([
            "type": "object",
            "properties": [
                "slug": [
                    "type": "string",
                    "description": "Skill slug, e.g. 'semantic-router-usage'."
                ]
            ],
            "required": ["slug"]
        ] as [String: Any])
    ),
    ClientTool(
        name: "search_skills",
        description: "Find skills matching a natural-language intent; returns slugs to load with read_skill.",
        inputSchema: AnyCodable([
            "type": "object",
            "properties": [
                "query": [
                    "type": "string",
                    "description": "The task or intent to match skills against (e.g. 'how do I add an mcp server')."
                ],
                "limit": [
                    "type": "number",
                    "description": "Maximum number of skills to return (default 5)."
                ]
            ],
            "required": ["query"]
        ] as [String: Any])
    ),
    ClientTool(
        name: "list_rules",
        description: "List the active system rules in effect through Agent Studio (filename + scope). Use read_rules to load their full text.",
        inputSchema: AnyCodable([
            "type": "object",
            "properties": [:]
        ] as [String: Any])
    ),
    ClientTool(
        name: "read_rules",
        description: "Load system rules to follow. With no argument, returns the full text of every ACTIVE rule (the effective ruleset). Pass a filename to read one specific rule.",
        inputSchema: AnyCodable([
            "type": "object",
            "properties": [
                "filename": [
                    "type": "string",
                    "description": "Optional. A specific rule filename from list_rules; omit to get all active rules combined."
                ]
            ]
        ] as [String: Any])
    ),
    ClientTool(
        name: "vault_inject",
        description: "Run a command that USES a secret from the Engur Vault without ever exposing the secret to you. Put `${vault:NAME}` references in `command` and/or `env_vars`; the router resolves them through the Vault broker, which shows the user the exact command and asks for command-scoped consent. The resolved command runs via /bin/zsh -c; stdout/stderr are returned with every secret value redacted to [REDACTED]. The raw secret is NEVER returned. NEVER use the `security` CLI or scan the keychain to get a secret — that bypasses consent.",
        inputSchema: AnyCodable([
            "type": "object",
            "properties": [
                "command": [
                    "type": "string",
                    "description": "Shell command to run (via /bin/zsh -c). May contain ${vault:NAME} references that get resolved before execution. This exact string is shown to the user for consent."
                ],
                "env_vars": [
                    "type": "object",
                    "description": "Optional environment variables merged into the command's process environment. Values may contain ${vault:NAME} references (the usual way to pass a secret, e.g. {\"CLOUDFLARE_API_TOKEN\": \"${vault:CF_TOKEN}\"})."
                ],
                "cwd": [
                    "type": "string",
                    "description": "Optional working directory to run the command in."
                ]
            ],
            "required": ["command"]
        ] as [String: Any])
    )
]

let ROUTER_TOOL_NAMES = Set(ROUTER_TOOLS.map { $0.name })

// MARK: - Main Server Lifecycle

let store = StoreManager()
let orchestrator = ChildMCPOrchestrator(namespace: namespace, idleMs: idleMs)

logErr("Loading cached catalog from \(store.routerConfigURL.path)")
if let ns = namespace {
    logErr("Namespace filter active: \"\(ns)\"")
}

// Initial cache load
await orchestrator.loadFromStore(store: store)

// Start Store Watcher for hot reloading configuration changes
let watcher = StoreWatcher(fileURL: store.routerConfigURL) {
    Task {
        logErr("[Watcher] Store change detected: rebuilding exposed surface...")
        await orchestrator.rebuild(store: store)
        sendNotification(method: "notifications/tools/list_changed", params: nil)
    }
}
watcher.start()

// Hook signals for clean process reap
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)

let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigIntSource.setEventHandler {
    Task {
        logErr("[Signal] SIGINT received, reaping warm children and exiting...")
        watcher.stop()
        await orchestrator.shutdown()
        exit(0)
    }
}
sigIntSource.resume()

let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
sigTermSource.setEventHandler {
    Task {
        logErr("[Signal] SIGTERM received, reaping warm children and exiting...")
        watcher.stop()
        await orchestrator.shutdown()
        exit(0)
    }
}
sigTermSource.resume()

// MARK: - Input Message Processor

func processRequest(_ req: JSONRPCRequest) async {
    let name = req.method
    let id = req.id
    let params = req.params ?? [:]
    
    switch name {
    case "initialize":
        let result = AnyCodable([
            "protocolVersion": "2024-11-05",
            "capabilities": [
                "tools": [
                    "listChanged": true
                ]
            ],
            "serverInfo": [
                "name": "semantic-mcp-router",
                "version": "1.0.0"
            ]
        ] as [String: Any])
        sendResponse(id: id, result: result, error: nil)
        
    case "tools/list":
        let directTools = await orchestrator.directExposedTools(store: store)
        let allTools = ROUTER_TOOLS + directTools
        
        let toolsArray = allTools.map { t in
            [
                "name": t.name,
                "description": t.description ?? "",
                "inputSchema": t.inputSchema?.value ?? [:]
            ] as [String: Any]
        }
        let result = AnyCodable([
            "tools": toolsArray
        ])
        sendResponse(id: id, result: result, error: nil)
        
    case "tools/call":
        guard let nameVal = params["name"],
              case .string(let toolName) = nameVal else {
            sendResponse(id: id, result: nil, error: JSONRPCError(code: -32602, message: "Missing tool name"))
            return
        }
        let toolArgs = params["arguments"]

        // Tracks the child tool actually executed (execute_tool target or a
        // direct-exposed tool) so the catch block can log a failure for it.
        // nil for router meta-tools (search_tools, list_servers, ...), which
        // are not logged.
        var executedChildTool: String? = nil

        do {
            if toolName == "search_tools" {
                guard let argsDict = toolArgs?.value as? [String: Any],
                      let query = argsDict["query"] as? String else {
                    sendResponse(id: id, result: nil, error: JSONRPCError(code: -32602, message: "Missing query parameter"))
                    return
                }
                let limit = (argsDict["limit"] as? Int) ?? 5
                let matches = await orchestrator.search(query: query, limit: limit)
                
                if matches.isEmpty {
                    // The index only holds tools from harvested servers. If servers
                    // are sitting in a non-AVAILABLE state, their tools are simply
                    // not indexed yet — surface them so the miss is explained, not
                    // mistaken for "no such tool exists".
                    let dormant = await orchestrator.listServers(store: store)
                        .filter { $0.state != .available }
                    var text = "No matching tools found for your query. Try different keywords, or list_servers / use_server to pull in a toolset."
                    if !dormant.isEmpty {
                        let lines = dormant.map { formatServerLine($0) }.joined(separator: "\n")
                        text += "\n\nNote: these servers have tools that are NOT yet searchable in their current state:\n\(lines)"
                    }
                    sendResponse(id: id, result: textResult(text: text), error: nil)
                    return
                }
                
                let formatted = matches.map { match in
                    let tool = match.tool
                    let pct = Int(match.confidence * 100)
                    
                    let prettySchema: String
                    if let data = tool.schemaJSON.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data),
                       let prettyData = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
                       let prettyString = String(data: prettyData, encoding: .utf8) {
                        prettySchema = prettyString
                    } else {
                        prettySchema = tool.schemaJSON
                    }
                    
                    return """
                    ### Tool: `\(tool.name)`
                    * **Server**: \(tool.serverName)
                    * **Confidence**: \(pct)% (\(match.reason))
                    * **Description**: \(tool.description)
                    * **Parameters (JSON Schema)**:
                    ```json
                    \(prettySchema)
                    ```
                    """
                }.joined(separator: "\n---\n\n")
                
                sendResponse(id: id, result: textResult(text: "Here are the top tools matching your query:\n\n\(formatted)"), error: nil)
                
            } else if toolName == "execute_tool" {
                guard let argsDict = toolArgs?.value as? [String: Any],
                      let targetName = argsDict["name"] as? String else {
                    sendResponse(id: id, result: nil, error: JSONRPCError(code: -32602, message: "Missing target tool name"))
                    return
                }
                let targetArgsObj = argsDict["arguments"] as? [String: Any] ?? [:]
                let targetArgs = targetArgsObj.mapValues { AnyCodable($0) }
                
                logErr("[Router] Routing execution: \(targetName)")
                executedChildTool = targetName
                let callResult = try await orchestrator.callTool(prefixedName: targetName, arguments: targetArgs, store: store)

                let result = RouterMiddleware.toolCallResult(callResult)
                RouterMiddleware.logCall(tool: targetName, ok: callResult.isError != true, store: store)
                sendResponse(id: id, result: result, error: nil)
                
            } else if toolName == "list_servers" {
                let servers = await orchestrator.listServers(store: store)
                if servers.isEmpty {
                    sendResponse(id: id, result: textResult(text: "No child servers are configured/eligible."), error: nil)
                    return
                }
                let lines = servers.map { formatServerLine($0) }.joined(separator: "\n")
                let legend = "State legend: AVAILABLE (tools ready) · NEEDS_ACTIVATION (run use_server to warm) · NEEDS_AUTH (missing credential) · FAILED (connect/harvest error) · EMPTY_BY_DESIGN (connected, exposes no tools)."
                sendResponse(id: id, result: textResult(text: "Child MCP servers:\n\n\(lines)\n\n\(legend)"), error: nil)
                
            } else if toolName == "use_server" {
                guard let argsDict = toolArgs?.value as? [String: Any],
                      let serverName = argsDict["name"] as? String else {
                    sendResponse(id: id, result: nil, error: JSONRPCError(code: -32602, message: "Missing server name"))
                    return
                }
                let tools = try await orchestrator.useServer(serverName: serverName, store: store)
                let text = "Server \"\(serverName)\" is now active and warm. Its tools (\(tools.count)):\n" +
                    (tools.isEmpty ? "(none)" : tools.map { "- \($0)" }.joined(separator: "\n"))
                sendResponse(id: id, result: textResult(text: text), error: nil)
                
            } else if toolName == "release_server" {
                guard let argsDict = toolArgs?.value as? [String: Any],
                      let serverName = argsDict["name"] as? String else {
                    sendResponse(id: id, result: nil, error: JSONRPCError(code: -32602, message: "Missing server name"))
                    return
                }
                await orchestrator.releaseServer(serverName: serverName)
                let text = "Server \"\(serverName)\" released — reaped and dropped from this session's search/execute."
                sendResponse(id: id, result: textResult(text: text), error: nil)
                
            } else if toolName == "list_skills" {
                let skills = store.listSkills().filter { $0.active }
                if skills.isEmpty {
                    sendResponse(id: id, result: textResult(text: "No active skills are available through Agent Studio."), error: nil)
                    return
                }
                let lines = skills.map { s in
                    "- **\(s.slug)** — \(s.description ?? s.title)"
                }.joined(separator: "\n")
                sendResponse(id: id, result: textResult(text: "Available skills (load full instructions with read_skill):\n\n\(lines)"), error: nil)
                
            } else if toolName == "read_skill" {
                guard let argsDict = toolArgs?.value as? [String: Any],
                      let slug = argsDict["slug"] as? String else {
                    sendResponse(id: id, result: nil, error: JSONRPCError(code: -32602, message: "Missing skill slug"))
                    return
                }
                guard let skill = store.readSkill(slug: slug) else {
                    sendResponse(id: id, result: nil, error: JSONRPCError(code: 404, message: "Skill \"\(slug)\" not found. Use list_skills or search_skills to find a valid slug."))
                    return
                }
                sendResponse(id: id, result: textResult(text: skill.body), error: nil)
                
            } else if toolName == "search_skills" {
                guard let argsDict = toolArgs?.value as? [String: Any],
                      let query = argsDict["query"] as? String else {
                    sendResponse(id: id, result: nil, error: JSONRPCError(code: -32602, message: "Missing query parameter"))
                    return
                }
                let limit = (argsDict["limit"] as? Int) ?? 5
                let skills = store.listSkills().filter { $0.active }
                if skills.isEmpty {
                    sendResponse(id: id, result: textResult(text: "No active skills are available to search."), error: nil)
                    return
                }
                
                let toolsForIndex = skills.map { s in
                    let realDescription = s.description ?? s.title
                    let bodyHead = String(s.body.prefix(500))
                    let blob = [s.title, realDescription, s.tags.joined(separator: " "), bodyHead]
                        .filter { !$0.isEmpty }
                        .joined(separator: " ")
                    
                    return IndexableTool(
                        name: s.slug,
                        description: blob,
                        serverName: "skills",
                        schemaJSON: "{}",
                        estimatedTokens: 0
                    )
                }
                
                let tempRanker = SemanticIndexSimulator()
                tempRanker.loadTools(toolsForIndex)
                let ranked = tempRanker.search(query: query, topK: limit)
                
                let formatted = ranked.map { r in
                    let pct = Int(r.confidence * 100)
                    let skillName = r.tool.name
                    let realDesc = skills.first { $0.slug == skillName }?.description ?? r.tool.name
                    return "- **\(skillName)** (\(pct)%) — \(realDesc)"
                }.joined(separator: "\n")
                
                sendResponse(id: id, result: textResult(text: "Skills matching your intent (load one with read_skill):\n\n\(formatted)"), error: nil)
                
            } else if toolName == "list_rules" {
                let rules = store.listRules().filter { $0.isActive }
                if rules.isEmpty {
                    sendResponse(id: id, result: textResult(text: "No active rules are in effect."), error: nil)
                    return
                }
                let lines = rules.map { r in
                    "- **\(r.filename)**\(r.isGlobal ? " (global)" : "")"
                }.joined(separator: "\n")
                sendResponse(id: id, result: textResult(text: "Active rules (load full text with read_rules):\n\n\(lines)"), error: nil)

            } else if toolName == "read_rules" {
                let argsDict = toolArgs?.value as? [String: Any]
                if let filename = argsDict?["filename"] as? String, !filename.isEmpty {
                    guard let body = store.readRule(filename: filename) else {
                        sendResponse(id: id, result: nil, error: JSONRPCError(code: 404, message: "Rule \"\(filename)\" not found. Use list_rules to find a valid filename."))
                        return
                    }
                    sendResponse(id: id, result: textResult(text: body), error: nil)
                    return
                }
                // No filename: return the full effective ruleset (every active rule).
                let rules = store.listRules().filter { $0.isActive }
                if rules.isEmpty {
                    sendResponse(id: id, result: textResult(text: "No active rules are in effect."), error: nil)
                    return
                }
                let composed = rules.compactMap { r -> String? in
                    guard let body = store.readRule(filename: r.filename) else { return nil }
                    return "## \(r.filename)\n\n\(body.trimmingCharacters(in: .whitespacesAndNewlines))"
                }.joined(separator: "\n\n---\n\n")
                sendResponse(id: id, result: textResult(text: composed), error: nil)

            } else if toolName == "vault_inject" {
                guard let argsDict = toolArgs?.value as? [String: Any],
                      let command = argsDict["command"] as? String, !command.isEmpty else {
                    sendResponse(id: id, result: nil, error: JSONRPCError(code: -32602, message: "Missing required 'command' parameter"))
                    return
                }
                let cwd = (argsDict["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                let rawEnv = (argsDict["env_vars"] as? [String: Any]) ?? [:]

                // Resolve every ${vault:NAME} in command + env_vars through the broker,
                // PASSING the full command so consent is shown and the grant is scoped
                // to (command, secret). Server label "vault_inject" marks the audit
                // trail as an agent-injected use.
                var secrets = Set<String>()
                var unresolved: [String] = []
                let resolvedCommand = VaultSecretResolver.resolveForInjection(
                    command, command: command, cwd: cwd, server: "vault_inject",
                    into: &secrets, unresolved: &unresolved)
                var resolvedEnv: [String: String] = [:]
                for (key, value) in rawEnv {
                    let str = (value as? String) ?? "\(value)"
                    resolvedEnv[key] = VaultSecretResolver.resolveForInjection(
                        str, command: command, cwd: cwd, server: "vault_inject",
                        into: &secrets, unresolved: &unresolved)
                }

                // Abort on ANY denial/absence — never run a partially-resolved command.
                if !unresolved.isEmpty {
                    let names = Array(Set(unresolved)).sorted().joined(separator: ", ")
                    RouterMiddleware.logCall(tool: "vault_inject", ok: false, error: "denied/unresolved: \(names)", store: store)
                    sendResponse(id: id, result: textResult(text: "vault_inject aborted: the following secret reference(s) could not be resolved (consent denied, secret absent, or Engur not running): \(names). The command was NOT run."), error: nil)
                    return
                }

                // Run the resolved command via /bin/zsh -c with env_vars merged in.
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
                proc.arguments = ["-c", resolvedCommand]
                var env = ProcessInfo.processInfo.environment
                for (k, v) in resolvedEnv { env[k] = v }
                proc.environment = env
                if let cwd { proc.currentDirectoryURL = URL(fileURLWithPath: cwd) }

                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe

                do {
                    try proc.run()
                } catch {
                    RouterMiddleware.logCall(tool: "vault_inject", ok: false, error: "spawn failed: \(error)", store: store)
                    sendResponse(id: id, result: textResult(text: "vault_inject failed to start the command: \(error.localizedDescription)"), error: nil)
                    return
                }
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                let exitCode = proc.terminationStatus

                // Redact every resolved secret value from output (hygiene; the real
                // boundary is the command-scoped consent above).
                func redact(_ s: String) -> String {
                    var out = s
                    for secret in secrets where !secret.isEmpty {
                        out = out.replacingOccurrences(of: secret, with: "[REDACTED]")
                    }
                    return out
                }
                let stdout = redact(String(data: outData, encoding: .utf8) ?? "")
                let stderr = redact(String(data: errData, encoding: .utf8) ?? "")

                RouterMiddleware.logCall(tool: "vault_inject", ok: exitCode == 0, store: store)

                var report = "Exit code: \(exitCode)"
                if !stdout.isEmpty { report += "\n\n--- stdout ---\n\(stdout)" }
                if !stderr.isEmpty { report += "\n\n--- stderr ---\n\(stderr)" }
                sendResponse(id: id, result: textResult(text: report), error: nil)

            } else if await orchestrator.isDirectTool(prefixedName: toolName, store: store) {
                logErr("[Router] Routing direct tool call: \(toolName)")
                executedChildTool = toolName
                var dictArgs: [String: AnyCodable]? = nil
                if let toolArgs = toolArgs, case .dictionary(let dict) = toolArgs {
                    dictArgs = dict
                }
                let callResult = try await orchestrator.callTool(prefixedName: toolName, arguments: dictArgs, store: store)
                let result = RouterMiddleware.toolCallResult(callResult)
                RouterMiddleware.logCall(tool: toolName, ok: callResult.isError != true, store: store)
                sendResponse(id: id, result: result, error: nil)
                
            } else {
                sendResponse(id: id, result: nil, error: JSONRPCError(code: -32601, message: "Method not found: \(toolName)"))
            }
        } catch {
            logErr("[Router] Error executing tool: \(error)")
            if let tool = executedChildTool {
                RouterMiddleware.logCall(tool: tool, ok: false, error: "\(error)", store: store)
            }
            sendResponse(id: id, result: nil, error: JSONRPCError(code: -32603, message: "Error: \(error.localizedDescription)"))
        }
        
    default:
        sendResponse(id: id, result: nil, error: JSONRPCError(code: -32601, message: "Method not found: \(name)"))
    }
}

// MARK: - Stdin Routing Loop

let inputHandle = FileHandle.standardInput
var lineBuffer = Data()

logErr("Central MCP router is running (cache-first, lazy spawn, hot-reload).")

do {
    for try await byte in inputHandle.bytes {
        if byte == 10 { // '\n'
            if let line = String(data: lineBuffer, encoding: .utf8) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    if let data = trimmed.data(using: .utf8) {
                        do {
                            let msg = try JSONDecoder().decode(JSONRPCMessage.self, from: data)
                            switch msg {
                            case .request(let req):
                                Task {
                                    await processRequest(req)
                                }
                            case .response(let resp):
                                logErr("[Router] Warning: Unexpected incoming response: id=\(resp.id)")
                            case .notification(let notif):
                                logErr("[Router] Stdin notification received: \(notif.method)")
                            }
                        } catch {
                            logErr("[Router] Failed to parse stdin message: \(trimmed). Error: \(error)")
                        }
                    }
                }
            }
            lineBuffer.removeAll()
        } else if byte != 13 { // skip '\r'
            lineBuffer.append(byte)
        }
    }
} catch {
    logErr("[Router] Stdin stream encountered error: \(error)")
}

// Clean shutdown on stdin EOF
logErr("[Router] Stdin EOF reached, shutting down...")
watcher.stop()
await orchestrator.shutdown()
exit(0)
