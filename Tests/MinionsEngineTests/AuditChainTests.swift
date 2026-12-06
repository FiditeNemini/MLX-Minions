import Foundation
import Testing

@testable import MinionsCore
@testable import MinionsEngine

/// ST-007: the pure chain logic. Behaviours ported from Minions' audit.rs tests.
@Suite struct AuditChainTests {
    static let agent = AuditActor.agent(
        id: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
        name: "Atlas"
    )
    static let task = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!

    static func detail(_ values: [String: AuditValue]) -> AuditDetail { try! AuditDetail(values) }

    /// Seals drafts into a chain the way a store would.
    static func chain(_ drafts: [AuditDraft]) -> [AuditEntry] {
        var out: [AuditEntry] = []
        for (index, draft) in drafts.enumerated() {
            out.append(
                AuditChain.seal(
                    draft,
                    sequence: Int64(index + 1),
                    timestampMs: 1_700_000_000_000 + Int64(index),
                    previousHash: out.last?.hash ?? .genesis
                )
            )
        }
        return out
    }

    static func sample() -> [AuditEntry] {
        chain([
            AuditDraft(
                actor: .user,
                action: .taskCreated,
                taskID: task,
                detail: detail(["prompt": .string("hi")])
            ),
            AuditDraft(actor: agent, action: .modelCall, taskID: task, detail: detail(["round": .int(1)])),
            AuditDraft(
                actor: agent,
                action: .toolCall,
                outcome: .error,
                taskID: task,
                parentSequence: 2,
                detail: detail(["name": .string("read_file")])
            ),
        ])
    }

    // MARK: Chain

    @Test func anIntactChainVerifies() {
        let result = AuditChain.verify(Self.sample())
        #expect(result.entryCount == 3)
        #expect(result.firstBreak == nil)
        #expect(result.head == Self.sample().last?.hash)
    }

    @Test func anEmptyChainVerifiesAtGenesis() {
        let result = AuditChain.verify([AuditEntry]())
        #expect(result == AuditVerification(entryCount: 0, head: .genesis, firstBreak: nil))
    }

    @Test func theFirstEntryLinksToGenesisAndEachLinksToTheLast() {
        let entries = Self.sample()
        #expect(entries[0].previousHash == .genesis)
        #expect(entries[1].previousHash == entries[0].hash)
        #expect(entries[2].previousHash == entries[1].hash)
    }

    @Test(arguments: 0..<3)
    func editingAnyFieldIsCaughtAtThatEntry(index: Int) throws {
        let edits: [(String, (inout AuditEntry) -> Void)] = [
            ("outcome", { $0.outcome = $0.outcome == .ok ? .error : .ok }),
            ("action", { $0.action = .taskDeleted }),
            ("timestamp", { $0.timestampMs += 1 }),
            ("actor", { $0.actor = .system }),
            ("task", { $0.taskID = UUID() }),
            ("parent", { $0.parentSequence = ($0.parentSequence ?? 0) + 1 }),
            ("detail", { $0.detail = Self.detail(["tampered": .bool(true)]) }),
        ]
        for (name, edit) in edits {
            var entries = Self.sample()
            edit(&entries[index])
            let result = AuditChain.verify(entries)
            #expect(
                result.firstBreak == AuditBreak(sequence: Int64(index + 1), reason: .hashMismatch),
                "editing \(name) of entry \(index + 1)"
            )
        }
    }

    @Test func rewritingAnEntryAndItsHashBreaksTheNextLink() {
        var entries = Self.sample()
        entries[0].outcome = .error
        entries[0].hash = AuditChain.hash(of: entries[0])
        #expect(AuditChain.verify(entries).firstBreak == AuditBreak(sequence: 2, reason: .brokenLink))
    }

    @Test func aDeletedMiddleEntryIsAGap() {
        var entries = Self.sample()
        entries.remove(at: 1)
        #expect(AuditChain.verify(entries).firstBreak == AuditBreak(sequence: 3, reason: .gap))
    }

    @Test func aDeletedFirstEntryIsAGap() {
        let entries = Array(Self.sample().dropFirst())
        #expect(AuditChain.verify(entries).firstBreak == AuditBreak(sequence: 2, reason: .gap))
    }

    @Test func swappedEntriesAreReordered() {
        var entries = Self.sample()
        entries.swapAt(1, 2)
        // Entry 3 arrives first where 2 is expected: reported as a gap; then 2 after 3 is reordered.
        #expect(AuditChain.verify(entries).firstBreak == AuditBreak(sequence: 3, reason: .gap))
        var repeated = Self.sample()
        repeated.insert(repeated[1], at: 2)
        #expect(AuditChain.verify(repeated).firstBreak == AuditBreak(sequence: 2, reason: .reordered))
    }

    @Test func aTruncatedTailVerifiesButItsHeadDiffers() {
        let full = AuditChain.verify(Self.sample())
        let truncated = AuditChain.verify(Self.sample().dropLast())
        #expect(truncated.firstBreak == nil)
        #expect(truncated.head != full.head)
        #expect(truncated.entryCount == 2)
    }

    // MARK: Canonical encoding

    @Test func detailKeyOrderDoesNotChangeTheHash() throws {
        let a = AuditDraft(
            actor: .system,
            action: .settingsSaved,
            detail: Self.detail(["z": .int(1), "a": .string("x"), "m": .null])
        )
        var pairs: [(String, AuditValue)] = [("m", .null), ("a", .string("x")), ("z", .int(1))]
        pairs.reverse()
        let b = AuditDraft(
            actor: .system,
            action: .settingsSaved,
            detail: Self.detail(Dictionary(uniqueKeysWithValues: pairs))
        )
        let one = AuditChain.seal(a, sequence: 1, timestampMs: 5, previousHash: .genesis)
        let two = AuditChain.seal(b, sequence: 1, timestampMs: 5, previousHash: .genesis)
        #expect(one.hash == two.hash)
    }

    @Test func similarEntriesHashDifferently() {
        func hash(_ detail: [String: AuditValue]) -> AuditHash {
            AuditChain.seal(
                AuditDraft(actor: .user, action: .settingsSaved, detail: Self.detail(detail)),
                sequence: 1,
                timestampMs: 0,
                previousHash: .genesis
            ).hash
        }
        // Length-prefixing keeps "ab"+"c" distinct from "a"+"bc", and types distinct from text.
        #expect(hash(["ab": .string("c")]) != hash(["a": .string("bc")]))
        #expect(hash(["a": .int(1)]) != hash(["a": .string("1")]))
        #expect(hash(["a": .bool(true)]) != hash(["a": .int(1)]))
        #expect(hash(["a": .null]) != hash(["a": .bool(false)]))
    }

    /// Pins the byte format. If this fails, the encoding changed and every stored chain would
    /// stop verifying: add a new domain tag and a migration instead of editing the expectation.
    @Test func knownAnswerPinsTheCanonicalEncodingAndHash() throws {
        let entry = AuditChain.seal(
            AuditDraft(
                actor: Self.agent,
                action: .toolCall,
                outcome: .denied,
                taskID: Self.task,
                parentSequence: 6,
                detail: Self.detail([
                    "name": .string("read_file Ünï ✓"), "round": .int(-2), "net": .bool(false), "none": .null,
                ])
            ),
            sequence: 7,
            timestampMs: 1_700_000_000_123,
            previousHash: AuditHash(bytes: Array(0..<32))
        )
        let hex = AuditChain.canonicalBytes(of: entry).map { String(format: "%02x", $0) }.joined()
        #expect(hex == Self.expectedCanonicalHex)
        #expect(entry.hash.hex == Self.expectedHash)
        #expect(
            AuditHash.genesis.hex == "a8ff5202c41b8f3d27485d84c93e45844c7475551dced1707f30029fcb696e9a"
        )
    }

    static let expectedCanonicalHex =
        "6d696e696f6e732e61756469742e656e7472792e7631000102030405060708090a0b0c0d0e0f1011"
        + "12131415161718191a1b1c1d1e1f00000000000000070000018bcfe5687b02111111112222333344"
        + "445555555555550000000541746c617301aaaaaaaabbbbccccddddeeeeeeeeeeee01000000000000"
        + "000600000009746f6f6c5f63616c6c0000000664656e69656400000004000000046e616d65030000"
        + "0013726561645f66696c6520c39c6ec3af20e29c93000000036e65740100000000046e6f6e650000"
        + "000005726f756e6402fffffffffffffffe"
    static let expectedHash = "99312f1a4765829a9ffc7d7a1dfc43ba40c14c3b55fa3c7ffb1281533b19557b"

    // MARK: Detail limits and redaction

    @Test func detailLimitsAreEnforced() throws {
        #expect(throws: AuditError.self) {
            _ = try AuditDetail(["a": .string(String(repeating: "x", count: AuditDetail.maxStringBytes + 1))])
        }
        #expect(throws: AuditError.self) {
            _ = try AuditDetail(
                Dictionary(uniqueKeysWithValues: (0...AuditDetail.maxEntries).map { ("k\($0)", .int(1)) })
            )
        }
        #expect(throws: AuditError.self) { _ = try AuditDetail(["": .null]) }
        #expect(throws: AuditError.self) {
            _ = try AuditDetail([String(repeating: "k", count: AuditDetail.maxKeyBytes + 1): .null])
        }
        // Total size: five just-under-limit strings exceed 32 KiB.
        let big = AuditValue.string(String(repeating: "x", count: AuditDetail.maxStringBytes))
        #expect(throws: AuditError.self) {
            _ = try AuditDetail(["a": big, "b": big, "c": big, "d": big, "e": big])
        }
        _ = try AuditDetail(["ok": big])
    }

    @Test func decodingEnforcesTheSameLimits() {
        let long = String(repeating: "x", count: AuditDetail.maxStringBytes + 1)
        let json = Data(#"{"a":"\#(long)"}"#.utf8)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(AuditDetail.self, from: json) }
    }

    @Test func secretsNeverReachAnEntry() throws {
        var redactor = AuditRedactor()
        let token = String(repeating: "f", count: 64)
        redactor.register(token)
        redactor.register("short")  // under the minimum: ignored
        let detail = try Self.detail([
            "brokerToken": .string("abc"),
            "endpoint": .string("http://h/?k=\(token)"),
            "note": .string("short stays"),
            "webAccess": .bool(false),
            "apiKey": .null,
            "usage_tokens": .int(12),
            "max_tokens": .int(64),
            "password": .int(1234),
            "Authorization": .string("Bearer x"),
            "key": .string("k"),
        ]).redactedForTest(redactor)
        let values = detail.values
        #expect(values["brokerToken"] == .string("[redacted]"))
        #expect(values["password"] == .string("[redacted]"))
        #expect(values["Authorization"] == .string("[redacted]"))
        #expect(values["key"] == .string("[redacted]"))
        #expect(values["endpoint"] == .string("http://h/?k=[redacted]"))
        #expect(values["note"] == .string("short stays"))
        #expect(values["webAccess"] == .bool(false))
        #expect(values["apiKey"] == .null)
        #expect(values["usage_tokens"] == .int(12), "token counts are not secrets")
        #expect(values["max_tokens"] == .int(64))
    }

    // MARK: Export

    @Test func anExportVerifiesAndTamperingIsCaught() throws {
        let entries = Self.chain([
            AuditDraft(
                actor: Self.agent,
                action: .modelCall,
                taskID: Self.task,
                detail: Self.detail(["text": .string("Ünïcode ✓ \u{1f}\n\"quoted\" /slash")])
            ),
            AuditDraft(actor: Self.agent, action: .toolCall, taskID: Self.task, parentSequence: 1),
            AuditDraft(actor: .user, action: .settingsSaved),
        ])
        let lines = try entries.map { try AuditChain.exportLine($0) }
        let file = Data(lines.joined(separator: Data([10])) + [10])
        let ok = try AuditChain.verifyExport(file)
        #expect(ok.firstBreak == nil)
        #expect(ok.entryCount == 3)
        #expect(ok.head == entries.last?.hash)

        let text = String(decoding: file, as: UTF8.self)
        let tampered = Data(text.replacingOccurrences(of: "settings_saved", with: "vpn_saved").utf8)
        #expect(
            try AuditChain.verifyExport(tampered).firstBreak == AuditBreak(sequence: 3, reason: .hashMismatch)
        )

        let dropped = Data(text.split(separator: "\n").dropFirst().joined(separator: "\n").utf8)
        #expect(try AuditChain.verifyExport(dropped).firstBreak == AuditBreak(sequence: 2, reason: .gap))

        let truncated = Data(text.split(separator: "\n").prefix(1).joined(separator: "\n").utf8)
        #expect(try AuditChain.verifyExport(truncated).head != ok.head)

        #expect(throws: AuditError.self) { try AuditChain.verifyExport(Data("not json\n".utf8)) }
    }

    @Test func entriesSurviveAJSONRoundTrip() throws {
        for entry in Self.sample() {
            let decoded = try JSONDecoder().decode(AuditEntry.self, from: AuditChain.exportLine(entry))
            #expect(decoded == entry)
            #expect(AuditChain.hash(of: decoded) == decoded.hash)
        }
    }

    @Test func hashesParseOnlyFromLowercaseHex() {
        let hash = AuditHash.genesis
        #expect(AuditHash(hex: hash.hex) == hash)
        #expect(AuditHash(hex: String(hash.hex.dropLast())) == nil)
        #expect(AuditHash(hex: String(repeating: "g", count: 64)) == nil)
        #expect(AuditHash(hex: hash.hex.uppercased()) == nil)
    }
}

extension AuditDetail {
    fileprivate func redactedForTest(_ redactor: AuditRedactor) throws -> AuditDetail {
        try redactor.redact(self)
    }
}
