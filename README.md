# swift-mcp-router

A native Swift implementation of a **Model Context Protocol (MCP) semantic router**.

It runs as a single MCP server that sits in front of many downstream MCP servers and
exposes a small, fixed tool surface. An agent host points at *one* router instead of
wiring up a dozen MCP servers directly, so the host's context stays flat regardless of
how large the underlying tool catalog is — child tool schemas only enter context
transiently, when they're searched for.

No Node.js or npm runtime dependency: it's pure Swift 6 with strict concurrency, and
spawns downstream servers itself only when a tool is actually invoked.

## How it works

- **Flat tool surface.** The router exposes 8 tools regardless of catalog size:
  `search_tools`, `execute_tool`, `list_servers`, `use_server`, `release_server`,
  `list_skills`, `read_skill`, `search_skills`.
- **Cache-first + lazy.** `search_tools` is served from cached schemas with zero child
  processes. A downstream server is spawned only on `execute_tool` / `use_server`, and
  idle servers are reaped (`AGENT_IDLE_MS`, default 120000).
- **Implicit or explicit access.** Agents can go straight `search_tools` → `execute_tool`
  (auto-spawns the owning server), or pin a server's full toolset in/out with
  `use_server` / `release_server`.

## Configuration

State lives under `~/.agent/` (override with the `AGENT_HOME` environment variable):
`router_config.json` (server definitions + exposure/overrides), cached child schemas,
and the `skills/` and `rules/` stores.

## Package layout

| Target | Role |
|---|---|
| `SwiftMCP` | JSON-RPC 2.0, an actor-based stdio transport, and an MCP client (handshake, list, call). |
| `SwiftMCPStore` | The `~/.agent` contract — server config, skills (YAML/HTML-comment frontmatter), and rules. |
| `SwiftMCPOps` | High-level orchestration: server listing/add, cached schema harvest, one-shot tool calls under structured-concurrency timeouts. |
| `swift-mcp-router` | The executable router; speaks MCP over stdio. |

## Build & test

Requires a Swift 6 toolchain and macOS 13+.

```bash
swift build -c release
swift test
```

The release binary is at `.build/release/swift-mcp-router`. Point an MCP client at it as
a stdio server (typically with `env.PATH` set to a login-shell PATH so it can resolve the
`npx`/`uvx` children it spawns).

## Related

This engine powers [Agent Studio](https://dech.app), a macOS control plane for wiring the
router across agent tools (Claude, Codex, Antigravity, and others) and managing shared
rules and skills.

## License

Apache-2.0. See [LICENSE](LICENSE).
