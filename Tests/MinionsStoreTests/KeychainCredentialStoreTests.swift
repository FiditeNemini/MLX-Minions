import Foundation
import MinionsEngine
import Testing

@testable import MinionsStore

/// Live tests against the login Keychain, each under its own service name so they never touch
/// real Minions credentials and clean up after themselves.
@Suite struct KeychainCredentialStoreTests {
    private func makeStore() -> (store: KeychainCredentialStore, service: String) {
        let service = "com.willdee.minions.tests.\(UUID().uuidString)"
        return (KeychainCredentialStore(service: service), service)
    }

    private func key(_ name: String) throws -> CredentialKey { try CredentialKey(name) }

    @Test func roundTripOverwriteAndRemove() throws {
        let (store, service) = makeStore()
        defer { cleanUp(service) }
        let github = try key("github")

        #expect(try store.secretNow(for: github) == nil)
        try store.setNow(Secret("first-value"), for: github)
        #expect(try store.secretNow(for: github)?.bytes == Data("first-value".utf8))

        try store.setNow(Secret("second-value"), for: github)
        #expect(try store.secretNow(for: github)?.bytes == Data("second-value".utf8))

        try store.removeNow(github)
        #expect(try store.secretNow(for: github) == nil)
    }

    @Test func removingAMissingKeyIsNotAnError() throws {
        let (store, service) = makeStore()
        defer { cleanUp(service) }
        try store.removeNow(try key("never-set"))
        #expect(try store.keysNow().isEmpty)
    }

    @Test func keysListsOnlyThisServiceNamesOnly() throws {
        let (store, service) = makeStore()
        let (other, otherService) = makeStore()
        defer {
            cleanUp(service)
            cleanUp(otherService)
        }
        try store.setNow(Secret("one"), for: try key("beta"))
        try store.setNow(Secret("two"), for: try key("alpha"))
        try other.setNow(Secret("elsewhere"), for: try key("gamma"))

        #expect(try store.keysNow().map(\.name) == ["alpha", "beta"])
        #expect(try other.keysNow().map(\.name) == ["gamma"])
    }

    /// Removes every item this test's service created, so a failed assertion leaves nothing behind.
    private func cleanUp(_ service: String) {
        let store = KeychainCredentialStore(service: service)
        for key in (try? store.keysNow()) ?? [] {
            try? store.removeNow(key)
        }
    }
}
