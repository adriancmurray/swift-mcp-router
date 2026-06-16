import Foundation
import Security

/// Resolves `${vault:NAME}` placeholders in MCP server environment values by
/// reading secrets from the macOS Keychain at child-spawn time.
///
/// This is the router-side half of Engur's Vault. The Engur UI stores API keys
/// in the login Keychain and writes only `${vault:NAME}` *references* into
/// `router_config.json`, so no plaintext key ever sits on disk. When the router
/// spawns a child server, `StdioTransport` runs each env value through
/// `resolve`, swapping references for the real secret in the child's process
/// environment.
///
/// ## Keychain selection
/// Secrets are shared between Engur (writer) and the router (reader) — two
/// separately-signed binaries — via the **data-protection keychain** with a
/// shared `keychain-access-groups` entitlement. When both carry a single such
/// group it is the implicit default, so queries need not name it (and no team
/// id is hardcoded here). Unsigned/dev builds have no entitlement, so the lookup
/// also tries the legacy file keychain — convenient for local development, where
/// cross-process sharing isn't expected to work anyway.
public enum VaultSecretResolver {
    /// Keychain service, shared verbatim with Engur's `VaultKeychain`.
    public static let service = "app.engur.vault"

    private static let prefix = "${vault:"

    /// Replace every `${vault:NAME}` occurrence in `value` using `lookup`.
    ///
    /// Unresolved references are left **verbatim** so a missing secret surfaces
    /// as a visible placeholder rather than a silent empty string. Pure and
    /// synchronous: the spawn path injects `keychainLookup`; tests inject their
    /// own.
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

    /// Convenience overload that resolves against the real Keychain.
    public static func resolve(_ value: String) -> String {
        resolve(value, lookup: keychainLookup)
    }

    /// Read one secret by account name. Tries the data-protection keychain
    /// (shared with Engur in signed builds) first, then the legacy file keychain
    /// (dev fallback). Returns nil if absent in both.
    public static func keychainLookup(_ name: String) -> String? {
        read(name: name, dataProtection: true) ?? read(name: name, dataProtection: false)
    }

    private static func read(name: String, dataProtection: Bool) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: name,
            kSecUseDataProtectionKeychain as String: dataProtection,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var ref: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &ref) == errSecSuccess,
              let data = ref as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
