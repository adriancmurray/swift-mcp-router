import Foundation
import SwiftMCP

/// Reasons a `RouterConfig` is rejected before being written to disk.
public enum RouterConfigError: Error, CustomStringConvertible {
    /// A server is keyed by an empty (or whitespace-only) name.
    case emptyServerName
    /// A server entry has neither a non-empty `command` nor a non-empty `url`.
    case serverMissingTransport(String)
    /// A namespace references a server name not present in `mcpServers`.
    case namespaceRefsUnknownServer(namespace: String, server: String)

    public var description: String {
        switch self {
        case .emptyServerName:
            return "router_config invalid: a server entry has an empty name"
        case .serverMissingTransport(let name):
            return "router_config invalid: server \"\(name)\" has neither a command nor a url"
        case .namespaceRefsUnknownServer(let namespace, let server):
            return "router_config invalid: namespace \"\(namespace)\" references unknown server \"\(server)\""
        }
    }
}

public final class StoreManager: Sendable {
    public let rootURL: URL
    
    public init(rootURL: URL? = nil) {
        if let rootURL = rootURL {
            self.rootURL = rootURL
        } else if let override = ProcessInfo.processInfo.environment["AGENT_HOME"], !override.trimmingCharacters(in: .whitespaces).isEmpty {
            self.rootURL = URL(fileURLWithPath: override)
        } else {
            self.rootURL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".agent")
        }
    }
    
    // MARK: - Directory Helpers
    
    public var routerConfigURL: URL { rootURL.appendingPathComponent("router_config.json") }
    public var skillsDirURL: URL { rootURL.appendingPathComponent("skills") }
    public var rulesDirURL: URL { rootURL.appendingPathComponent("rules") }
    public var rulesStateURL: URL { rootURL.appendingPathComponent("rules_state.json") }
    public var schemasDirURL: URL { rootURL.appendingPathComponent("mcp").appendingPathComponent("schemas") }
    public var usageURL: URL { rootURL.appendingPathComponent("usage.json") }
    
    public func schemaDirURL(for serverName: String) -> URL {
        schemasDirURL.appendingPathComponent(serverName)
    }
    
    /// Create necessary store directories if they are absent
    public func ensureScaffold() throws {
        let fm = FileManager.default
        for url in [rootURL, skillsDirURL, rulesDirURL, schemasDirURL] {
            if !fm.fileExists(atPath: url.path) {
                try fm.createDirectory(at: url, withIntermediateDirectories: true)
            }
        }
    }
    
    // MARK: - Low-Level File I/O
    
    private func atomicWrite(fileURL: URL, data: Data) throws {
        let dir = fileURL.deletingLastPathComponent()
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        
        let tmpURL = dir.appendingPathComponent(".\(fileURL.lastPathComponent).\(ProcessInfo.processInfo.processIdentifier).\(Int(Date().timeIntervalSince1970)).tmp")
        try data.write(to: tmpURL, options: .atomic)
        
        if fm.fileExists(atPath: fileURL.path) {
            _ = try fm.replaceItemAt(fileURL, withItemAt: tmpURL)
        } else {
            try fm.moveItem(at: tmpURL, to: fileURL)
        }
    }
    
    private func atomicWriteJSON<T: Encodable>(_ fileURL: URL, value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try encoder.encode(value)
        if let str = String(data: data, encoding: .utf8) {
            let withNewline = str + "\n"
            if let withNewlineData = withNewline.data(using: .utf8) {
                data = withNewlineData
            }
        }
        try atomicWrite(fileURL: fileURL, data: data)
    }
    
    // MARK: - Server Configuration
    
    public func readRouterConfig() -> RouterConfig {
        guard FileManager.default.fileExists(atPath: routerConfigURL.path) else {
            return RouterConfig(mcpServers: [:])
        }
        do {
            let data = try Data(contentsOf: routerConfigURL)
            return try JSONDecoder().decode(RouterConfig.self, from: data)
        } catch {
            mcpLog("[StoreManager] Failed to read/parse router_config.json: \(error)")
            return RouterConfig(mcpServers: [:])
        }
    }
    
    /// Validate a `RouterConfig` before it is allowed to hit disk.
    ///
    /// This is the single seam every write path funnels through, so an invalid
    /// shape can never be persisted to `router_config.json`. Rejects:
    /// - an empty server name (map key),
    /// - a server entry with neither a non-empty `command` nor a non-empty `url`
    ///   (no usable transport — local stdio vs. remote HTTP),
    /// - a namespace whose member list references a server absent from `mcpServers`.
    public func validateRouterConfig(_ config: RouterConfig) throws {
        for (name, entry) in config.mcpServers {
            if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw RouterConfigError.emptyServerName
            }
            let hasCommand = !(entry.command ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasURL = !(entry.url ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if !hasCommand && !hasURL {
                throw RouterConfigError.serverMissingTransport(name)
            }
        }
        for (nsName, ns) in config.namespaces ?? [:] {
            for server in ns.servers where config.mcpServers[server] == nil {
                throw RouterConfigError.namespaceRefsUnknownServer(namespace: nsName, server: server)
            }
        }
    }

    public func writeRouterConfig(_ config: RouterConfig) throws {
        try validateRouterConfig(config)
        try atomicWriteJSON(routerConfigURL, value: config)
    }
    
    public func listServers() -> [ServerInfo] {
        let config = readRouterConfig()
        return config.mcpServers.map { (name, entry) in
            ServerInfo(
                name: name,
                command: entry.command ?? "",
                args: entry.args ?? [],
                env: entry.env ?? [:],
                url: entry.url,
                headers: entry.headers ?? [:],
                disabled: entry.disabled ?? false,
                tools: entry.tools ?? [:],
                exposure: entry.exposure ?? .routed,
                active: entry.disabled != true
            )
        }.sorted { $0.name.compare($1.name) == .orderedAscending }
    }
    
    public func addServer(name: String, entry: ServerEntry) throws {
        try ensureScaffold()
        var config = readRouterConfig()
        let prev = config.mcpServers[name]
        var merged = entry
        merged.tools = entry.tools ?? prev?.tools
        merged.exposure = entry.exposure ?? prev?.exposure
        config.mcpServers[name] = merged
        try writeRouterConfig(config)
    }
    
    public func setExposure(name: String, mode: ExposureMode) throws {
        var config = readRouterConfig()
        guard var entry = config.mcpServers[name] else {
            mcpLog("[StoreManager] setExposure: server \"\(name)\" not found")
            return
        }
        if mode == .routed {
            entry.exposure = nil // drop default
        } else {
            entry.exposure = mode
        }
        config.mcpServers[name] = entry
        try writeRouterConfig(config)
    }
    
    public func exposureFor(name: String) -> ExposureMode {
        let config = readRouterConfig()
        return config.mcpServers[name]?.exposure ?? .routed
    }
    
    public func toggleServer(name: String, active: Bool) throws {
        var config = readRouterConfig()
        guard var entry = config.mcpServers[name] else {
            mcpLog("[StoreManager] toggleServer: server \"\(name)\" not found")
            return
        }
        if active {
            entry.disabled = nil
        } else {
            entry.disabled = true
        }
        config.mcpServers[name] = entry
        try writeRouterConfig(config)
    }
    
    public func removeServer(name: String) throws {
        var config = readRouterConfig()
        guard config.mcpServers.keys.contains(name) else {
            mcpLog("[StoreManager] removeServer: server \"\(name)\" not found")
            return
        }
        config.mcpServers.removeValue(forKey: name)
        try writeRouterConfig(config)
    }
    
    // MARK: - Namespaces
    
    public struct NamespaceInfo: Sendable, Equatable, Identifiable {
        public var id: String { name }
        public var name: String
        public var servers: [String]
        public var description: String?
        
        public init(name: String, servers: [String], description: String? = nil) {
            self.name = name
            self.servers = servers
            self.description = description
        }
    }
    
    public func listNamespaces() -> [NamespaceInfo] {
        let config = readRouterConfig()
        let ns = config.namespaces ?? [:]
        return ns.map { (name, value) in
            NamespaceInfo(name: name, servers: value.servers, description: value.description)
        }.sorted { $0.name.compare($1.name) == .orderedAscending }
    }
    
    public func setNamespace(name: String, servers: [String], description: String?) throws {
        var config = readRouterConfig()
        var ns = config.namespaces ?? [:]
        ns[name] = Namespace(servers: servers, description: description)
        config.namespaces = ns
        try writeRouterConfig(config)
    }
    
    public func resolveServersForNamespace(_ namespaceName: String?) throws -> [ServerInfo] {
        let all = listServers()
        guard let nsName = namespaceName, !nsName.trimmingCharacters(in: .whitespaces).isEmpty else {
            return all
        }
        
        let config = readRouterConfig()
        guard let ns = config.namespaces?[nsName] else {
            throw NSError(domain: "StoreManager", code: 404, userInfo: [NSLocalizedDescriptionKey: "namespace \"\(nsName)\" not found"])
        }
        
        let byName = Dictionary(uniqueKeysWithValues: all.map { ($0.name, $0) })
        var resolved: [ServerInfo] = []
        for name in ns.servers {
            if let server = byName[name] {
                resolved.append(server)
            } else {
                mcpLog("[StoreManager] namespace \"\(nsName)\" references unknown server \"\(name)\" (skipped)")
            }
        }
        return resolved.sorted { $0.name.compare($1.name) == .orderedAscending }
    }
    
    public func removeNamespace(name: String) throws {
        var config = readRouterConfig()
        guard var ns = config.namespaces, ns.keys.contains(name) else {
            mcpLog("[StoreManager] removeNamespace: namespace \"\(name)\" not found")
            return
        }
        ns.removeValue(forKey: name)
        config.namespaces = ns.isEmpty ? nil : ns
        try writeRouterConfig(config)
    }
    
    // MARK: - Per-tool overrides
    
    public func setToolOverride(server: String, tool: String, override: ToolOverride) throws {
        var config = readRouterConfig()
        guard var entry = config.mcpServers[server] else {
            mcpLog("[StoreManager] setToolOverride: server \"\(server)\" not found")
            return
        }
        var tools = entry.tools ?? [:]
        let prev = tools[tool]
        let merged = ToolOverride(
            enabled: override.enabled ?? prev?.enabled,
            nameOverride: override.nameOverride ?? prev?.nameOverride,
            descriptionOverride: override.descriptionOverride ?? prev?.descriptionOverride
        )
        tools[tool] = merged
        entry.tools = tools
        config.mcpServers[server] = entry
        try writeRouterConfig(config)
    }
    
    public func clearToolOverride(server: String, tool: String) throws {
        var config = readRouterConfig()
        guard var entry = config.mcpServers[server], var tools = entry.tools, tools.keys.contains(tool) else {
            return
        }
        tools.removeValue(forKey: tool)
        entry.tools = tools.isEmpty ? nil : tools
        config.mcpServers[server] = entry
        try writeRouterConfig(config)
    }
    
    // MARK: - Rules (rules/ + rules_state.json)
    
    public func readRulesState() -> RulesState {
        guard FileManager.default.fileExists(atPath: rulesStateURL.path) else {
            return [:]
        }
        do {
            let data = try Data(contentsOf: rulesStateURL)
            return try JSONDecoder().decode(RulesState.self, from: data)
        } catch {
            mcpLog("[StoreManager] Failed to read rules_state.json: \(error)")
            return [:]
        }
    }
    
    public func writeRulesState(_ state: RulesState) throws {
        try atomicWriteJSON(rulesStateURL, value: state)
    }
    
    public func listRules() -> [RuleInfo] {
        guard FileManager.default.fileExists(atPath: rulesDirURL.path) else { return [] }
        let state = readRulesState()
        do {
            let files = try FileManager.default.contentsOfDirectory(atPath: rulesDirURL.path)
            var rules: [RuleInfo] = []
            let junk: Set<String> = [".DS_Store", ".git", ".gitignore", ".localized"]
            for file in files {
                // Include markdown/.mdc rules AND editor dotfile-rules
                // (.cursorrules/.clinerules), but skip OS/VCS junk like .DS_Store.
                if !junk.contains(file) && (file.hasSuffix(".md") || file.hasSuffix(".mdc") || file.hasPrefix(".")) {
                    let st = state[file]
                    rules.append(RuleInfo(
                        filename: file,
                        editor: inferEditor(filename: file),
                        isActive: st?.isActive ?? true,
                        isGlobal: st?.isGlobal ?? true
                    ))
                }
            }
            return rules.sorted { $0.filename.compare($1.filename) == .orderedAscending }
        } catch {
            mcpLog("[StoreManager] Failed to list rules: \(error)")
            return []
        }
    }
    
    /// Read a rule file's raw markdown by filename. Live read-through (no cache)
    /// so the router always serves the current on-disk version.
    public func readRule(filename: String) -> String? {
        let url = rulesDirURL.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    public func inferEditor(filename: String) -> RuleEditor {
        let f = filename.lowercased()
        if f.contains("cursor") || f.hasSuffix(".mdc") { return .cursor }
        if f.contains("cline") { return .cline }
        if f.contains("copilot") { return .copilot }
        if f.contains("kiro") || f.contains("steering") { return .kiro }
        return .generic
    }
    
    public func deployRule(filename: String, workspaceDir: String, editor: RuleEditor) -> String? {
        let sourceURL = rulesDirURL.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            mcpLog("[StoreManager] deployRule: source rule \"\(filename)\" not found")
            return nil
        }
        
        let content: String
        do {
            content = try String(contentsOf: sourceURL, encoding: .utf8)
        } catch {
            mcpLog("[StoreManager] deployRule: failed to read source \"\(filename)\": \(error)")
            return nil
        }
        
        let workspaceURL = URL(fileURLWithPath: workspaceDir)
        let targetURL: URL
        switch editor {
        case .cursor:
            if filename.hasSuffix(".mdc") {
                let rulesDir = workspaceURL.appendingPathComponent(".cursor").appendingPathComponent("rules")
                try? FileManager.default.createDirectory(at: rulesDir, withIntermediateDirectories: true)
                targetURL = rulesDir.appendingPathComponent(filename)
            } else {
                targetURL = workspaceURL.appendingPathComponent(".cursorrules")
            }
        case .cline:
            targetURL = workspaceURL.appendingPathComponent(".clinerules")
        case .copilot:
            let githubDir = workspaceURL.appendingPathComponent(".github")
            try? FileManager.default.createDirectory(at: githubDir, withIntermediateDirectories: true)
            targetURL = githubDir.appendingPathComponent("copilot-instructions.md")
        case .kiro:
            let kiroDir = workspaceURL.appendingPathComponent(".kiro").appendingPathComponent("steering")
            try? FileManager.default.createDirectory(at: kiroDir, withIntermediateDirectories: true)
            targetURL = kiroDir.appendingPathComponent(filename)
        case .generic:
            targetURL = workspaceURL.appendingPathComponent(filename)
        }
        
        do {
            try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: targetURL, atomically: true, encoding: .utf8)
            return targetURL.path
        } catch {
            mcpLog("[StoreManager] deployRule: failed to write to \"\(targetURL.path)\": \(error)")
            return nil
        }
    }
    
    // MARK: - Tool Schemas
    
    public func writeToolSchemas(serverName: String, tools: [ToolDefinition]) throws {
        let dir = schemaDirURL(for: serverName)
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        
        // Clear old tool definitions for this server
        if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for file in files {
                if file.pathExtension == "json" {
                    try? fm.removeItem(at: file)
                }
            }
        }
        
        for tool in tools {
            guard !tool.name.isEmpty else { continue }
            let safeName = tool.name.replacingOccurrences(of: "[^a-zA-Z0-9._-]", with: "_", options: .regularExpression)
            let fileURL = dir.appendingPathComponent("\(safeName).json")
            try atomicWriteJSON(fileURL, value: tool)
        }
    }
    
    public func listIndexableTools() -> [IndexableToolRecord] {
        guard FileManager.default.fileExists(atPath: schemasDirURL.path) else { return [] }
        let cfg = readRouterConfig()
        var records: [IndexableToolRecord] = []
        
        do {
            let serverDirs = try FileManager.default.contentsOfDirectory(at: schemasDirURL, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false }
            
            for serverDir in serverDirs {
                let serverName = serverDir.lastPathComponent
                let overrides = cfg.mcpServers[serverName]?.tools ?? [:]
                
                let files = try FileManager.default.contentsOfDirectory(at: serverDir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
                    .filter { $0.pathExtension == "json" }
                
                for fileURL in files {
                    do {
                        let data = try Data(contentsOf: fileURL)
                        guard let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                              let originalName = raw["name"] as? String else { continue }
                        
                        let ov = overrides[originalName]
                        if ov?.enabled == false { continue }
                        
                        let name = ov?.nameOverride ?? originalName
                        let description = ov?.descriptionOverride ?? (raw["description"] as? String ?? "")
                        
                        var schemaJSON = String(data: data, encoding: .utf8) ?? ""
                        if ov?.nameOverride != nil || ov?.descriptionOverride != nil {
                            var mutated = raw
                            mutated["name"] = name
                            mutated["description"] = description
                            let mutatedData = try JSONSerialization.data(withJSONObject: mutated, options: [.prettyPrinted, .sortedKeys])
                            if let str = String(data: mutatedData, encoding: .utf8) {
                                schemaJSON = str + "\n"
                            }
                        }
                        
                        records.append(IndexableToolRecord(name: name, description: description, serverName: serverName, schemaJSON: schemaJSON))
                    } catch {
                        mcpLog("[StoreManager] failed to read schema \(fileURL.lastPathComponent): \(error)")
                    }
                }
            }
        } catch {
            mcpLog("[StoreManager] failed to list indexable tools: \(error)")
        }
        
        return records.sorted { $0.name.compare($1.name) == .orderedAscending }
    }
    
    // MARK: - Usage
    
    public func readUsage() -> Usage {
        guard FileManager.default.fileExists(atPath: usageURL.path) else {
            return [:]
        }
        do {
            let data = try Data(contentsOf: usageURL)
            return try JSONDecoder().decode(Usage.self, from: data)
        } catch {
            mcpLog("[StoreManager] Failed to read usage.json: \(error)")
            return [:]
        }
    }
    
    public func recordToolUse(toolName: String, delta: Int = 1) {
        guard !toolName.isEmpty else { return }
        do {
            var usage = readUsage()
            usage[toolName] = (usage[toolName] ?? 0) + delta
            try atomicWriteJSON(usageURL, value: usage)
        } catch {
            mcpLog("[StoreManager] Failed to record usage for \"\(toolName)\": \(error)")
        }
    }
    
    // MARK: - Skills (skills/<slug>.md)
    
    public func listSkills() -> [Skill] {
        guard FileManager.default.fileExists(atPath: skillsDirURL.path) else { return [] }
        do {
            let files = try FileManager.default.contentsOfDirectory(at: skillsDirURL, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
                .filter { $0.pathExtension == "md" }
            
            var skills: [Skill] = []
            for fileURL in files {
                do {
                    let content = try String(contentsOf: fileURL, encoding: .utf8)
                    let baseName = fileURL.deletingPathExtension().lastPathComponent
                    skills.append(parseSkill(content: content, fileBaseName: baseName))
                } catch {
                    mcpLog("[StoreManager] Failed to read skill \"\(fileURL.lastPathComponent)\": \(error)")
                }
            }
            return skills.sorted { $0.title.compare($1.title) == .orderedAscending }
        } catch {
            mcpLog("[StoreManager] Failed to list skills: \(error)")
            return []
        }
    }
    
    public func readSkill(slug: String) -> Skill? {
        let fileURL = skillsDirURL.appendingPathComponent("\(slug).md")
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        do {
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            return parseSkill(content: content, fileBaseName: slug)
        } catch {
            mcpLog("[StoreManager] Failed to read skill \"\(slug)\": \(error)")
            return nil
        }
    }
    
    public func writeSkill(_ input: Skill) throws -> String {
        try ensureScaffold()
        let slug = skillSlug(title: input.title)
        
        let header = """
        <!--
        title: \(input.title)
        active: \(input.active)
        tags: \(input.tags.joined(separator: ","))
        -->
        
        
        """
        
        var body = input.body
        if body.hasPrefix("<!--") {
            if let endIdx = body.range(of: "-->") {
                body = body[endIdx.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        
        let fileURL = skillsDirURL.appendingPathComponent("\(slug).md")
        let fullContent = header + body
        try fullContent.write(to: fileURL, atomically: true, encoding: .utf8)
        return slug
    }
    
    public func toggleSkill(slug: String, active: Bool) throws {
        guard var skill = readSkill(slug: slug) else {
            mcpLog("[StoreManager] toggleSkill: skill \"\(slug)\" not found")
            return
        }
        skill.active = active
        _ = try writeSkill(skill)
    }
    
    public func deleteSkill(slug: String) throws {
        let fileURL = skillsDirURL.appendingPathComponent("\(slug).md")
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
    }
    
    // MARK: - Skill Parsing Utilities
    
    public func skillSlug(title: String) -> String {
        return title.lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .replacingOccurrences(of: "[^a-z0-9_-]", with: "", options: .regularExpression)
    }
    
    private func parseSkill(content: String, fileBaseName: String) -> Skill {
        let (metadata, body) = StoreManager.parseSkillMetadata(content: content)
        
        let title = metadata["title"] ?? metadata["name"] ?? fileBaseName
        let active = metadata["active"].map { $0.lowercased() == "true" } ?? true
        let tags = metadata["tags"].map { StoreManager.parseTags($0) } ?? []
        
        var description = metadata["description"]
        if description == nil || description?.isEmpty == true {
            let firstMeaningful = body.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty && !$0.hasPrefix("#") }
            description = firstMeaningful ?? "Description details"
        }
        
        return Skill(
            slug: skillSlug(title: title),
            title: title,
            description: description,
            active: active,
            tags: tags,
            body: body
        )
    }
    
    private static func parseTags(_ val: String) -> [String] {
        var s = val.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("[") && s.hasSuffix("]") {
            s = String(s.dropFirst().dropLast())
        }
        return s.components(separatedBy: ",")
            .map { stripQuotes($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.isEmpty }
    }
    
    public static func parseSkillMetadata(content: String) -> (metadata: [String: String], body: String) {
        let lines = content.components(separatedBy: .newlines)
        
        if content.hasPrefix("---") {
            var frontmatterLines: [String] = []
            var bodyLines: [String] = []
            var inFrontmatter = false
            var parsedFences = 0
            
            for line in lines {
                if line.trimmingCharacters(in: .whitespaces) == "---" {
                    parsedFences += 1
                    if parsedFences == 1 {
                        inFrontmatter = true
                    } else if parsedFences == 2 {
                        inFrontmatter = false
                    }
                    continue
                }
                
                if inFrontmatter {
                    frontmatterLines.append(line)
                } else if parsedFences >= 2 {
                    bodyLines.append(line)
                }
            }
            
            if parsedFences >= 2 {
                let metadata = parseYAMLishLines(frontmatterLines)
                return (metadata, bodyLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        
        if content.hasPrefix("<!--") {
            if let endIdx = content.range(of: "-->") {
                let metadataBlock = content[content.startIndex..<endIdx.lowerBound]
                let body = content[endIdx.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                let metadataLines = metadataBlock.components(separatedBy: .newlines)
                let metadata = parseYAMLishLines(metadataLines)
                return (metadata, body)
            }
        }
        
        return ([:], content.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    
    private static func parseYAMLishLines(_ lines: [String]) -> [String: String] {
        var dict: [String: String] = [:]
        var currentKey: String? = nil
        var blockLines: [String] = []
        var blockMode: String? = nil
        var keyIndent = 0
        
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            
            if let key = currentKey, let mode = blockMode {
                let indent = line.prefix(while: { $0 == " " || $0 == "\t" }).count
                if indent <= keyIndent && !trimmed.isEmpty {
                    dict[key] = processBlock(blockLines, mode: mode)
                    currentKey = nil
                    blockMode = nil
                    blockLines.removeAll()
                } else {
                    blockLines.append(line)
                    continue
                }
            }
            
            let components = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            if components.count == 2 {
                let key = components[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let val = components[1].trimmingCharacters(in: .whitespacesAndNewlines)
                let indent = line.prefix(while: { $0 == " " || $0 == "\t" }).count
                
                if val.hasPrefix(">") || val.hasPrefix("|") {
                    currentKey = key
                    blockMode = String(val.prefix(1))
                    keyIndent = indent
                    blockLines.removeAll()
                } else {
                    dict[key] = stripQuotes(val)
                }
            }
        }
        
        if let key = currentKey, let mode = blockMode {
            dict[key] = processBlock(blockLines, mode: mode)
        }
        
        return dict
    }
    
    private static func stripQuotes(_ s: String) -> String {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2 {
            let first = trimmed.first
            let last = trimmed.last
            if (first == "\"" && last == "\"") || (first == "'" && last == "'") {
                return String(trimmed.dropFirst().dropLast())
            }
        }
        return trimmed
    }
    
    private static func processBlock(_ lines: [String], mode: String) -> String {
        guard !lines.isEmpty else { return "" }
        
        let nonElines = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let minIndent = nonElines.map { $0.prefix(while: { $0 == " " || $0 == "\t" }).count }.min() ?? 0
        
        let cleaned = lines.map { line -> String in
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                return ""
            }
            return String(line.dropFirst(minIndent))
        }
        
        if mode == ">" {
            var result = ""
            var currentParagraph: [String] = []
            for line in cleaned {
                let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.isEmpty {
                    if !currentParagraph.isEmpty {
                        result += currentParagraph.joined(separator: " ") + "\n\n"
                        currentParagraph.removeAll()
                    }
                } else {
                    currentParagraph.append(t)
                }
            }
            if !currentParagraph.isEmpty {
                result += currentParagraph.joined(separator: " ")
            }
            return result.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            return cleaned.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
