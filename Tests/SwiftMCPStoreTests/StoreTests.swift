import XCTest
import SwiftMCP
@testable import SwiftMCPStore

final class StoreTests: XCTestCase {
    
    var tempDirectoryURL: URL!
    var store: StoreManager!
    
    override func setUp() {
        super.setUp();
        let uuid = UUID().uuidString
        tempDirectoryURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("store-tests-\(uuid)")
        try? FileManager.default.createDirectory(at: tempDirectoryURL, withIntermediateDirectories: true)
        store = StoreManager(rootURL: tempDirectoryURL)
    }
    
    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDirectoryURL)
        super.tearDown()
    }
    
    func testScaffolding() throws {
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.skillsDirURL.path))
        try store.ensureScaffold()
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.skillsDirURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.rulesDirURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.schemasDirURL.path))
    }
    
    func testRouterConfigAddListAndRemoveServer() throws {
        try store.ensureScaffold()
        
        let initialServers = store.listServers()
        XCTAssertEqual(initialServers.count, 0)
        
        // Add server
        let entry = ServerEntry(
            command: "node",
            args: ["test.js"],
            env: ["DEBUG": "true"],
            disabled: false,
            tools: ["original": ToolOverride(enabled: true, nameOverride: "exposed_name")],
            exposure: .direct
        )
        try store.addServer(name: "test-server", entry: entry)
        
        let servers = store.listServers()
        XCTAssertEqual(servers.count, 1)
        XCTAssertEqual(servers[0].name, "test-server")
        XCTAssertEqual(servers[0].command, "node")
        XCTAssertEqual(servers[0].args, ["test.js"])
        XCTAssertEqual(servers[0].env, ["DEBUG": "true"])
        XCTAssertEqual(servers[0].disabled, false)
        XCTAssertEqual(servers[0].exposure, .direct)
        XCTAssertEqual(servers[0].active, true)
        
        // Toggle server
        try store.toggleServer(name: "test-server", active: false)
        let disabledServers = store.listServers()
        XCTAssertEqual(disabledServers[0].disabled, true)
        XCTAssertEqual(disabledServers[0].active, false)
        
        // Remove server
        try store.removeServer(name: "test-server")
        let finalServers = store.listServers()
        XCTAssertEqual(finalServers.count, 0)
    }
    
    func testNamespaceResolution() throws {
        try store.ensureScaffold()
        
        // Add two servers
        try store.addServer(name: "server-a", entry: ServerEntry(command: "a"))
        try store.addServer(name: "server-b", entry: ServerEntry(command: "b"))
        
        // A namespace referencing a server absent from mcpServers is rejected
        // at write time by validateRouterConfig.
        XCTAssertThrowsError(try store.setNamespace(name: "group-1", servers: ["server-a", "server-missing"], description: "Test Description"))

        // Define a valid namespace (only known servers).
        try store.setNamespace(name: "group-1", servers: ["server-a"], description: "Test Description")

        let namespaces = store.listNamespaces()
        XCTAssertEqual(namespaces.count, 1)
        XCTAssertEqual(namespaces[0].name, "group-1")
        XCTAssertEqual(namespaces[0].servers, ["server-a"])
        XCTAssertEqual(namespaces[0].description, "Test Description")

        // Resolve namespace
        let resolved = try store.resolveServersForNamespace("group-1")
        XCTAssertEqual(resolved.count, 1)
        XCTAssertEqual(resolved[0].name, "server-a")

        // Resolve invalid namespace should throw
        XCTAssertThrowsError(try store.resolveServersForNamespace("invalid-group"))
        
        // Resolve nil/empty namespace should return all servers
        let resolvedAll = try store.resolveServersForNamespace(nil)
        XCTAssertEqual(resolvedAll.count, 2)
    }
    
    func testValidateRouterConfig() throws {
        // Valid: local stdio (command) and remote (url) entries.
        XCTAssertNoThrow(try store.validateRouterConfig(
            RouterConfig(mcpServers: [
                "local": ServerEntry(command: "node"),
                "remote": ServerEntry(url: "https://example.com/mcp"),
            ])
        ))

        // Empty server name.
        XCTAssertThrowsError(try store.validateRouterConfig(
            RouterConfig(mcpServers: ["": ServerEntry(command: "node")])
        )) { error in
            guard case RouterConfigError.emptyServerName = error else {
                return XCTFail("expected emptyServerName, got \(error)")
            }
        }

        // No transport: neither command nor url.
        XCTAssertThrowsError(try store.validateRouterConfig(
            RouterConfig(mcpServers: ["bad": ServerEntry(args: ["x"])])
        )) { error in
            guard case RouterConfigError.serverMissingTransport("bad") = error else {
                return XCTFail("expected serverMissingTransport(bad), got \(error)")
            }
        }

        // Whitespace-only command counts as no transport.
        XCTAssertThrowsError(try store.validateRouterConfig(
            RouterConfig(mcpServers: ["blank": ServerEntry(command: "   ")])
        )) { error in
            guard case RouterConfigError.serverMissingTransport("blank") = error else {
                return XCTFail("expected serverMissingTransport(blank), got \(error)")
            }
        }

        // Namespace references an unknown server.
        XCTAssertThrowsError(try store.validateRouterConfig(
            RouterConfig(
                mcpServers: ["known": ServerEntry(command: "node")],
                namespaces: ["grp": Namespace(servers: ["known", "ghost"])]
            )
        )) { error in
            guard case RouterConfigError.namespaceRefsUnknownServer(namespace: "grp", server: "ghost") = error else {
                return XCTFail("expected namespaceRefsUnknownServer(grp, ghost), got \(error)")
            }
        }
    }

    func testRuleStateLifecycle() throws {
        try store.ensureScaffold()
        
        let initialRules = store.listRules()
        XCTAssertEqual(initialRules.count, 0)
        
        // Write mock files
        let fm = FileManager.default
        try "rule-a-content".write(to: store.rulesDirURL.appendingPathComponent("rule-a.md"), atomically: true, encoding: .utf8)
        try "rule-b-content".write(to: store.rulesDirURL.appendingPathComponent("rule-b.mdc"), atomically: true, encoding: .utf8)
        
        // Check rule inference
        let rules = store.listRules()
        XCTAssertEqual(rules.count, 2)
        XCTAssertEqual(rules[0].filename, "rule-a.md")
        XCTAssertEqual(rules[0].editor, .generic)
        XCTAssertEqual(rules[1].filename, "rule-b.mdc")
        XCTAssertEqual(rules[1].editor, .cursor)
        
        // Save states
        var state: RulesState = [:]
        state["rule-a.md"] = RuleState(isActive: false, isGlobal: true)
        state["rule-b.mdc"] = RuleState(isActive: true, isGlobal: false)
        try store.writeRulesState(state)
        
        let reloadedRules = store.listRules()
        XCTAssertEqual(reloadedRules[0].isActive, false)
        XCTAssertEqual(reloadedRules[0].isGlobal, true)
        XCTAssertEqual(reloadedRules[1].isActive, true)
        XCTAssertEqual(reloadedRules[1].isGlobal, false)
    }
    
    func testSkillFrontmatterYAMLAndHTMLParsing() throws {
        let yamlContent = """
        ---
        title: "Test YAML Skill"
        description: >
            This is a folded description
            spanning multiple lines
            for test purposes.
        active: false
        tags: [test, skill, yaml]
        ---
        # Test Skill Body
        This is the body of the skill.
        """
        
        let (yamlMeta, yamlBody) = StoreManager.parseSkillMetadata(content: yamlContent)
        XCTAssertEqual(yamlMeta["title"], "Test YAML Skill")
        XCTAssertEqual(yamlMeta["active"], "false")
        XCTAssertEqual(yamlMeta["tags"], "[test, skill, yaml]")
        XCTAssertEqual(yamlMeta["description"], "This is a folded description spanning multiple lines for test purposes.")
        XCTAssertEqual(yamlBody, "# Test Skill Body\nThis is the body of the skill.")
        
        let htmlContent = """
        <!--
        title: Test HTML Skill
        active: true
        tags: html, skill, test
        description: Short description
        -->
        # Body content
        """
        
        let (htmlMeta, htmlBody) = StoreManager.parseSkillMetadata(content: htmlContent)
        XCTAssertEqual(htmlMeta["title"], "Test HTML Skill")
        XCTAssertEqual(htmlMeta["active"], "true")
        XCTAssertEqual(htmlMeta["tags"], "html, skill, test")
        XCTAssertEqual(htmlMeta["description"], "Short description")
        XCTAssertEqual(htmlBody, "# Body content")
    }
    
    func testSkillCRUDLifecycle() throws {
        try store.ensureScaffold()
        
        let skill = Skill(
            slug: "test-skill",
            title: "Test Skill",
            description: "A short test skill",
            active: true,
            tags: ["test", "crud"],
            body: "A short test skill"
        )
        
        let slug = try store.writeSkill(skill)
        XCTAssertEqual(slug, "test-skill")
        
        let skills = store.listSkills()
        XCTAssertEqual(skills.count, 1)
        XCTAssertEqual(skills[0].title, "Test Skill")
        XCTAssertEqual(skills[0].description, "A short test skill")
        XCTAssertEqual(skills[0].active, true)
        XCTAssertEqual(skills[0].tags, ["test", "crud"])
        XCTAssertEqual(skills[0].body, "A short test skill")
        
        // Toggle skill
        try store.toggleSkill(slug: "test-skill", active: false)
        let updatedSkill = store.readSkill(slug: "test-skill")
        XCTAssertEqual(updatedSkill?.active, false)
        
        // Delete skill
        try store.deleteSkill(slug: "test-skill")
        XCTAssertEqual(store.listSkills().count, 0)
    }
}
