import Foundation

/// Resolves `${vault:NAME}` placeholders in MCP server environment values at
/// child-spawn time by asking Engur's Vault broker for each referenced secret.
///
/// The Engur UI stores API keys in the macOS Keychain and writes only
/// `${vault:NAME}` *references* into `router_config.json`, so no plaintext key
/// ever sits on disk. When the router spawns a child server, `StdioTransport`
/// runs each env value through `resolve`, swapping references for the real
/// secret (with the user's approval) in the child's process environment.
///
/// ## Why a broker, not a shared Keychain
/// Cross-process Keychain sharing (a shared `keychain-access-groups` entitlement)
/// is unusable here: macOS AMFI SIGKILLs a bundled CLI helper that carries that
/// restricted entitlement without a provisioning profile. So resolution goes
/// through a local broker (`swift-vault-broker`, hosted by Engur), which checks
/// the caller's code signature + the user's policy before returning a value.
/// If Engur isn't running, the broker call fails and the placeholder is left
/// verbatim — a visible failure, never a silent empty value.
public enum VaultSecretResolver {
    private static let prefix = "${vault:"

    /// Replace every `${vault:NAME}` occurrence in `value` using `lookup`.
    /// Unresolved references are left **verbatim**. Pure + synchronous: the spawn
    /// path injects the broker lookup; tests inject their own.
    public static func resolve(_ value: String, lookup: (String) -> String?) -> String {
        guard value.contains(prefix) else { return value }
        var result = ""
        var rest = Substring(value)
        while let open = rest.range(of: prefix) {
            result += rest[..<open.lowerBound]
            let afterOpen = rest[open.upperBound...]
            guard let close = afterOpen.firstIndex(of: "}") else {
                // Unterminated placeholder: emit the remainder verbatim and stop.
                result += rest[open.lowerBound...]
                return result
            }
            let name = String(afterOpen[..<close])
            result += lookup(name) ?? (prefix + name + "}")
            rest = afterOpen[afterOpen.index(after: close)...]
        }
        result += rest
        return result
    }

    /// Resolve against Engur's Vault broker, forwarding `server` so the approval
    /// prompt can name the requester.
    public static func resolve(_ value: String, server: String?) -> String {
        resolve(value) { name in VaultBrokerClient.resolve(name: name, server: server) }
    }
}
