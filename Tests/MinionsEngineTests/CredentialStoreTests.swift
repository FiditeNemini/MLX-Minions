import Foundation
import Testing

@testable import MinionsEngine

@Suite struct CredentialKeyTests {
    @Test func acceptsLettersDigitsDotUnderscoreDash() throws {
        let key = try CredentialKey("integration.github_token-2")
        #expect(key.name == "integration.github_token-2")
        #expect(key.description == "integration.github_token-2")
    }

    @Test func rejectsEmpty() {
        #expect(throws: CredentialKeyError.empty) { try CredentialKey("") }
    }

    @Test func acceptsExactlyTheMaximumLengthAndRejectsOneMore() throws {
        let longest = String(repeating: "a", count: CredentialKey.maximumLength)
        #expect(try CredentialKey(longest).name == longest)
        let tooLong = longest + "a"
        #expect(throws: CredentialKeyError.tooLong(maximum: 128)) { try CredentialKey(tooLong) }
    }

    @Test(arguments: [
        "a/b",  // path separator
        "a b",  // space
        "a\nb",  // newline
        "a\u{0}b",  // NUL
        "../etc",  // traversal
        "name;rm",  // shell metacharacter
        "x'OR'1",  // SQL-ish
        "café",  // non-ASCII
        "emoji🔑",  // emoji
        "a\"b",  // quote
        "%2e%2e",  // percent-encoding
        "a:b",  // colon
        "a\u{200B}b",  // zero-width space
    ])
    func rejectsHostileNames(_ name: String) {
        #expect(throws: CredentialKeyError.invalidCharacter) { try CredentialKey(name) }
    }

    @Test func errorsDoNotEchoTheName() {
        do {
            _ = try CredentialKey("secret-looking/name")
            Issue.record("expected a throw")
        } catch {
            #expect(!String(describing: error).contains("secret-looking"))
            #expect(!String(reflecting: error).contains("secret-looking"))
        }
    }
}

@Suite struct SecretRedactionTests {
    private let secret = Secret("hunter2-token")

    @Test func descriptionIsRedacted() {
        #expect(String(describing: secret) == "Secret(redacted)")
        #expect(secret.description == "Secret(redacted)")
    }

    @Test func debugDescriptionIsRedacted() {
        #expect(String(reflecting: secret) == "Secret(redacted)")
    }

    @Test func interpolationIsRedacted() {
        let text = "token=\(secret) and \(String(describing: secret))"
        #expect(!text.contains("hunter2"))
        #expect(text == "token=Secret(redacted) and Secret(redacted)")
    }

    @Test func mirrorExposesNoChildren() {
        #expect(Mirror(reflecting: secret).children.isEmpty)
    }

    @Test func bytesAreTheValueButNotPrinted() {
        #expect(secret.bytes == Data("hunter2-token".utf8))
        #expect(Secret(bytes: Data([1, 2, 3])).bytes == Data([1, 2, 3]))
    }
}

@Suite struct InMemoryCredentialStoreTests {
    private func key(_ name: String) throws -> CredentialKey { try CredentialKey(name) }

    @Test func roundTripOverwriteAndRemove() async throws {
        let store = InMemoryCredentialStore()
        let github = try key("github")
        #expect(await store.secret(for: github) == nil)

        await store.set(Secret("first"), for: github)
        #expect(await store.secret(for: github)?.bytes == Data("first".utf8))

        await store.set(Secret("second"), for: github)
        #expect(await store.secret(for: github)?.bytes == Data("second".utf8))

        await store.remove(github)
        #expect(await store.secret(for: github) == nil)
    }

    @Test func removingAMissingKeyIsNotAnError() async throws {
        let store = InMemoryCredentialStore()
        await store.remove(try key("never-set"))
        #expect(await store.keys().isEmpty)
    }

    @Test func keysListsNamesOnlySortedAndSkipsRemoved() async throws {
        let store = InMemoryCredentialStore()
        await store.set(Secret("b-value"), for: try key("beta"))
        await store.set(Secret("a-value"), for: try key("alpha"))
        await store.set(Secret("g-value"), for: try key("gamma"))
        await store.remove(try key("gamma"))
        let names = await store.keys().map(\.name)
        #expect(names == ["alpha", "beta"])
    }
}
