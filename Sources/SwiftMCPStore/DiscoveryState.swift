import Foundation

/// The unambiguous discovery state of an MCP server, shared by the router
/// (`list_servers` / `search_tools` output) and the app UI so the two never
/// disagree. Replaces the old `[active] (cold) — 0 tools` rendering, which
/// could mean any of five different things (needs-auth, not-warmed,
/// schema-not-harvested, a connection error, or genuinely empty).
///
/// The `rawValue` is the exact wire token used in router text output, e.g.
/// `- **Figma MCP Server** [NEEDS_AUTH] — 401 from https://mcp.figma.com/mcp`.
public enum DiscoveryState: String, Codable, Sendable, Equatable, CaseIterable {
    /// Tools were harvested and are indexed — ready to search/execute.
    case available = "AVAILABLE"
    /// Cold and never warmed/harvested this session. Run `use_server` / Refresh
    /// to connect and discover its tools.
    case needsActivation = "NEEDS_ACTIVATION"
    /// Connection requires credentials that are missing — an HTTP 401/403, or a
    /// `${vault:NAME}` reference with no value in the Vault.
    case needsAuth = "NEEDS_AUTH"
    /// A connect or harvest attempt failed (timeout, connection refused, crash,
    /// protocol error). The `error` carries the reason.
    case failed = "FAILED"
    /// Connected successfully but the server genuinely exposes zero tools.
    case emptyByDesign = "EMPTY_BY_DESIGN"

    /// Signals observed about a server, fed to `classify`. Pure data so the same
    /// computation runs in the router actor and on the app's main actor.
    public struct Signals: Sendable, Equatable {
        /// Number of cached/indexed tool schemas for the server.
        public var toolCount: Int
        /// The last connect/harvest error string this session, if any.
        public var harvestError: String?
        /// Whether a connect/harvest was actually attempted (server is warm, or a
        /// harvest ran). Distinguishes "never tried" from "tried and got nothing".
        public var attempted: Bool
        /// A `${vault:NAME}` reference in env/headers with no value in the Vault.
        public var hasUnresolvedSecret: Bool

        public init(toolCount: Int, harvestError: String? = nil, attempted: Bool = false, hasUnresolvedSecret: Bool = false) {
            self.toolCount = toolCount
            self.harvestError = harvestError
            self.attempted = attempted
            self.hasUnresolvedSecret = hasUnresolvedSecret
        }
    }

    /// Classify a server's discovery state from observable signals. Precedence:
    /// real tools win; then a missing credential; then a recorded error
    /// (auth-shaped → NEEDS_AUTH, else FAILED); then attempted-but-empty; else
    /// not-yet-activated.
    public static func classify(_ s: Signals) -> DiscoveryState {
        if s.toolCount > 0 { return .available }
        if s.hasUnresolvedSecret { return .needsAuth }
        if let err = s.harvestError, !err.isEmpty {
            return isAuthError(err) ? .needsAuth : .failed
        }
        if s.attempted { return .emptyByDesign }
        return .needsActivation
    }

    /// Heuristic: does an error string look like an authentication/authorization
    /// failure (so we can label it NEEDS_AUTH rather than a generic FAILED)?
    public static func isAuthError(_ message: String) -> Bool {
        let l = message.lowercased()
        return l.contains("401")
            || l.contains("403")
            || l.contains("unauthorized")
            || l.contains("forbidden")
            || l.contains("authentication")
            || l.contains("invalid token")
            || l.contains("missing token")
            || l.contains("api key")
            || l.contains("apikey")
    }

    /// Short human label for UI badges (the `rawValue` is the machine token).
    public var label: String {
        switch self {
        case .available:       return "Available"
        case .needsActivation: return "Not activated"
        case .needsAuth:       return "Needs auth"
        case .failed:          return "Failed"
        case .emptyByDesign:   return "Empty"
        }
    }
}
