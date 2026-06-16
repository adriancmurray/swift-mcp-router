import XCTest
@testable import SwiftMCP

/// Unit tests for the pure `${vault:NAME}` substitution. The Keychain read is
/// injected, so these run hermetically with no Keychain access.
final class VaultSecretResolverTests: XCTestCase {
    private let always: (String) -> String? = { "SECRET(\($0))" }
    private let never: (String) -> String? = { _ in nil }

    func testPlainValuePassesThrough() {
        XCTAssertEqual(VaultSecretResolver.resolve("plain-value", lookup: always), "plain-value")
    }

    func testSingleReferenceResolves() {
        XCTAssertEqual(VaultSecretResolver.resolve("${vault:OPENAI_API_KEY}", lookup: always),
                       "SECRET(OPENAI_API_KEY)")
    }

    func testEmbeddedReferenceResolves() {
        XCTAssertEqual(VaultSecretResolver.resolve("Bearer ${vault:TOKEN} done", lookup: always),
                       "Bearer SECRET(TOKEN) done")
    }

    func testMultipleReferencesResolve() {
        XCTAssertEqual(VaultSecretResolver.resolve("${vault:A}/${vault:B}", lookup: { $0 == "A" ? "1" : "2" }),
                       "1/2")
    }

    func testUnresolvedReferenceLeftVerbatim() {
        // A missing secret must stay visible, never collapse to "".
        XCTAssertEqual(VaultSecretResolver.resolve("${vault:MISSING}", lookup: never),
                       "${vault:MISSING}")
    }

    func testUnterminatedPlaceholderLeftVerbatim() {
        XCTAssertEqual(VaultSecretResolver.resolve("prefix ${vault:OOPS no brace", lookup: always),
                       "prefix ${vault:OOPS no brace")
    }

    func testDottedAndDashedNames() {
        XCTAssertEqual(VaultSecretResolver.resolve("${vault:com.acme.key-1}", lookup: always),
                       "SECRET(com.acme.key-1)")
    }
}
