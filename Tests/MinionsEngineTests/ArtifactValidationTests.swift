import Foundation
import MinionsCore
import Testing

@testable import MinionsEngine

// RT-016: artifact field validation. Names are untrusted model output: rejected, never sanitised.

@Suite struct ArtifactValidationTests {
    @Test(arguments: ["findings.md", "data_v2-final.csv", "a", "x.tar.gz", "x..y", "UPPER.TXT"])
    func plainNamesAreAccepted(name: String) throws {
        #expect(try ArtifactRules.validateName(name) == name)
    }

    @Test(arguments: [
        "../x", "..", ".", "/etc/passwd", "a/b", "a\\b", ".hidden", "a\0b", "a\nb", "a\tb", "a b",
        "caf\u{e9}.txt", "\u{202E}txt.exe", "name\u{7F}", "C:evil", "a:b",
    ])
    func hostileNamesAreRejected(name: String) {
        #expect(throws: ArtifactValidationError.self) { try ArtifactRules.validateName(name) }
    }

    @Test func emptyAndOverlongNamesAreRejectedWithTheirReason() {
        #expect(throws: ArtifactValidationError.emptyName) { try ArtifactRules.validateName("") }
        #expect(throws: ArtifactValidationError.nameTooLong(limit: 100)) {
            try ArtifactRules.validateName(String(repeating: "a", count: 10_000))
        }
        #expect(throws: ArtifactValidationError.nameTooLong(limit: 100)) {
            try ArtifactRules.validateName(String(repeating: "a", count: 101))
        }
        #expect(throws: Never.self) { try ArtifactRules.validateName(String(repeating: "a", count: 100)) }
    }

    @Test func specificReasonsAreReported() {
        #expect(throws: ArtifactValidationError.nameStartsWithDot) { try ArtifactRules.validateName(".env") }
        #expect(throws: ArtifactValidationError.nameHasDisallowedCharacter) {
            try ArtifactRules.validateName("../x")
        }
        #expect(throws: ArtifactValidationError.nameHasDisallowedCharacter) {
            try ArtifactRules.validateName("a\0b")
        }
    }

    @Test func sha256MustBe64LowercaseHex() {
        #expect(ArtifactRules.isValidSHA256(String(repeating: "a", count: 64)))
        #expect(ArtifactRules.isValidSHA256(String(repeating: "0123456789abcdef", count: 4)))
        #expect(!ArtifactRules.isValidSHA256(String(repeating: "A", count: 64)))
        #expect(!ArtifactRules.isValidSHA256(String(repeating: "a", count: 63)))
        #expect(!ArtifactRules.isValidSHA256(String(repeating: "a", count: 65)))
        #expect(!ArtifactRules.isValidSHA256(String(repeating: "g", count: 64)))
        #expect(!ArtifactRules.isValidSHA256(String(repeating: "a", count: 63) + "/"))
        #expect(!ArtifactRules.isValidSHA256(""))
        #expect(throws: ArtifactValidationError.invalidSHA256) { try ArtifactRules.validateSHA256("abc") }
    }

    @Test func mediaTypesAreNormalisedAndStrict() throws {
        #expect(try ArtifactRules.validateMediaType("Text/Markdown") == "text/markdown")
        #expect(try ArtifactRules.validateMediaType("application/vnd.api+json") == "application/vnd.api+json")
        for bad in [
            "", "text", "/x", "x/", "a/b/c", "text/plain; charset=utf-8", "a b/c", "a/b\0", "\u{e9}/x",
        ] {
            #expect(throws: ArtifactValidationError.invalidMediaType) {
                try ArtifactRules.validateMediaType(bad)
            }
        }
    }

    @Test func recordRoundTripsThroughCodable() throws {
        let record = ArtifactRecord(
            id: UUID(),
            sha256: String(repeating: "ab", count: 32),
            byteSize: 42,
            name: "x.md",
            mediaType: "text/markdown",
            taskID: UUID(),
            agentID: UUID(),
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let decoded = try JSONDecoder().decode(ArtifactRecord.self, from: JSONEncoder().encode(record))
        #expect(decoded == record)
    }
}
