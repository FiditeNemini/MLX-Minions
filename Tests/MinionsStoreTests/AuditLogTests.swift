import Foundation
import GRDB
import MinionsCore
import MinionsEngine
import Testing

@testable import MinionsStore

/// ST-007: the audit log on SQLite.
@Suite struct AuditLogTests {
    static let agent = AuditActor.agent(id: UUID(), name: "Atlas")

    static func draft(
        _ action: AuditAction = .toolCall,
        task: UUID? = nil,
        actor: AuditActor = agent,
        outcome: AuditOutcome = .ok,
        parent: Int64? = nil,
        _ detail: [String: AuditValue] = [:]
    ) throws -> AuditDraft {
        AuditDraft(
            actor: actor,
            action: action,
            outcome: outcome,
            taskID: task,
            parentSequence: parent,
            detail: try AuditDetail(detail)
        )
    }

    static func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("minions-audit-\(UUID().uuidString)")
    }

    /// Removes the append-only triggers so a test can edit rows the way an attacker with the file could.
    static func dropTriggers(_ database: MinionsDatabase) throws {
        try database.writer.write { db in
            try db.execute(sql: "DROP TRIGGER audit_entries_no_update")
            try db.execute(sql: "DROP TRIGGER audit_entries_no_delete")
        }
    }

    // MARK: Appending

    @Test func appendAssignsConsecutiveSequencesAndLinks() async throws {
        let log = GRDBAuditLog(
            database: try .inMemory(),
            now: { Date(timeIntervalSince1970: 1_700_000_000.1239) }
        )
        let task = UUID()
        let first = try await log.append(
            Self.draft(.taskCreated, task: task, actor: .user, ["prompt": .string("hi")])
        )
        let call = try await log.append(Self.draft(.modelCall, task: task, ["round": .int(1)]))
        let tool = try await log.append(
            Self.draft(.toolCall, task: task, outcome: .error, parent: call.sequence)
        )
        #expect([first.sequence, call.sequence, tool.sequence] == [1, 2, 3])
        #expect(first.previousHash == .genesis)
        #expect(call.previousHash == first.hash)
        #expect(tool.previousHash == call.hash)
        #expect(first.timestampMs == 1_700_000_000_123)
        let result = try await log.verify()
        #expect(result == AuditVerification(entryCount: 3, head: tool.hash, firstBreak: nil))
        #expect(try await log.head() == AuditHead(entryCount: 3, hash: tool.hash))
    }

    @Test func anEmptyLogHasGenesisHead() async throws {
        let log = GRDBAuditLog(database: try .inMemory())
        #expect(try await log.head() == AuditHead(entryCount: 0, hash: .genesis))
        #expect(try await log.verify().isIntact)
    }

    @Test func aParentMustBeAnEarlierEntry() async throws {
        let log = GRDBAuditLog(database: try .inMemory())
        await #expect(throws: AuditError.invalidParent(1)) {
            try await log.append(Self.draft(parent: 1))
        }
        let first = try await log.append(Self.draft())
        await #expect(throws: AuditError.invalidParent(2)) {
            try await log.append(Self.draft(parent: 2))
        }
        await #expect(throws: AuditError.invalidParent(0)) {
            try await log.append(Self.draft(parent: 0))
        }
        _ = try await log.append(Self.draft(parent: first.sequence))
        // Rejected appends left no gap.
        #expect(try await log.verify().entryCount == 2)
    }

    @Test func storedEntriesReadBackExactly() async throws {
        let log = GRDBAuditLog(database: try .inMemory())
        let task = UUID()
        let written = try await log.append(
            Self.draft(
                .changesApplied,
                task: task,
                [
                    "text": .string("Ünïcode ✓ \u{1f}\n\"q\""), "n": .int(Int64.min), "ok": .bool(true),
                    "x": .null,
                ]
            )
        )
        let read = try await log.entries(matching: .all, before: nil, limit: 10)
        #expect(read == [written])
        #expect(AuditChain.hash(of: read[0]) == read[0].hash)
    }

    @Test func secretsNeverReachTheStore() async throws {
        let database = try MinionsDatabase.inMemory()
        let log = GRDBAuditLog(database: database)
        let token = String(repeating: "f", count: 64)
        await log.registerSecret(token)
        let entry = try await log.append(
            Self.draft(
                .settingsSaved,
                actor: .user,
                [
                    "brokerToken": .string("abc"), "endpoint": .string("http://h/?k=\(token)"),
                    "max_tokens": .int(64),
                ]
            )
        )
        #expect(entry.detail.values["brokerToken"] == .string("[redacted]"))
        #expect(entry.detail.values["endpoint"] == .string("http://h/?k=[redacted]"))
        #expect(entry.detail.values["max_tokens"] == .int(64))
        let raw = try await database.writer.read {
            try String.fetchOne($0, sql: "SELECT detail FROM audit_entries")
        }
        #expect(raw?.contains(token) == false)
        #expect(raw?.contains("abc") == false)
        #expect(try await log.verify().isIntact)
    }

    @Test func oversizedDetailNeverReachesAppend() throws {
        let tooLong = String(repeating: "x", count: AuditDetail.maxStringBytes + 1)
        #expect(throws: AuditError.self) {
            _ = try Self.draft(.toolCall, ["a": .string(tooLong)])
        }
    }

    // MARK: Querying

    @Test func entriesPageNewestFirstAndFilter() async throws {
        let log = GRDBAuditLog(database: try .inMemory())
        let t1 = UUID()
        let t2 = UUID()
        let other = UUID()
        for i in 0..<6 {
            _ = try await log.append(
                Self.draft(
                    i.isMultiple(of: 2) ? .modelCall : .toolCall,
                    task: i < 3 ? t1 : t2,
                    actor: i == 5 ? .agent(id: other, name: "Other") : Self.agent,
                    outcome: i == 4 ? .error : .ok
                )
            )
        }
        let all = try await log.entries(matching: .all, before: nil, limit: 100)
        #expect(all.map(\.sequence) == [6, 5, 4, 3, 2, 1])
        let page = try await log.entries(matching: .all, before: 4, limit: 2)
        #expect(page.map(\.sequence) == [3, 2])
        #expect(
            try await log.entries(matching: AuditFilter(taskID: t1), before: nil, limit: 10).map(\.sequence)
                == [3, 2, 1]
        )
        #expect(
            try await log.entries(matching: AuditFilter(action: .toolCall), before: nil, limit: 10).map(
                \.sequence
            ) == [6, 4, 2]
        )
        #expect(
            try await log.entries(matching: AuditFilter(outcome: .error), before: nil, limit: 10).map(
                \.sequence
            ) == [5]
        )
        #expect(
            try await log.entries(matching: AuditFilter(agentID: other), before: nil, limit: 10).map(
                \.sequence
            ) == [6]
        )
        let combined = AuditFilter(taskID: t2, action: .modelCall)
        #expect(try await log.entries(matching: combined, before: 6, limit: 10).map(\.sequence) == [5])
        #expect(try await log.entries(matching: .all, before: nil, limit: 0).count == 1)
        #expect(try await log.entries(matching: .all, before: 1, limit: 10).isEmpty)
    }

    // MARK: Append-only and tamper evidence

    @Test func theDatabaseRefusesEditsAndDeletes() async throws {
        let database = try MinionsDatabase.inMemory()
        let log = GRDBAuditLog(database: database)
        _ = try await log.append(Self.draft())
        #expect(throws: DatabaseError.self) {
            try database.writer.write {
                try $0.execute(sql: "UPDATE audit_entries SET outcome = 'ok' WHERE seq = 1")
            }
        }
        #expect(throws: DatabaseError.self) {
            try database.writer.write { try $0.execute(sql: "DELETE FROM audit_entries WHERE seq = 1") }
        }
        #expect(try await log.verify().isIntact)
    }

    /// Each stored column, edited around the triggers, is caught at that entry.
    @Test(arguments: [
        ("at_ms", "at_ms + 1"),
        ("actor_kind", "'system'"),
        ("actor_agent_name", "'Mallory'"),
        ("task_id", "'11111111-1111-1111-1111-111111111111'"),
        ("parent_seq", "1"),
        ("action", "'task_deleted'"),
        ("outcome", "'denied'"),
        ("detail", "'{\"x\":1}'"),
    ])
    func tamperingWithAnyFieldIsDetected(column: String, value: String) async throws {
        let database = try MinionsDatabase.inMemory()
        let log = GRDBAuditLog(database: database)
        for _ in 0..<4 { _ = try await log.append(Self.draft(task: UUID(), ["n": .int(1)])) }
        try Self.dropTriggers(database)
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE audit_entries SET \(column) = \(value) WHERE seq = 3")
        }
        let result = try await log.verify()
        #expect(result.firstBreak == AuditBreak(sequence: 3, reason: .hashMismatch), "column \(column)")
        #expect(result.entryCount == 4)
    }

    @Test func tamperingWithTheHashColumnsBreaksTheLink() async throws {
        let database = try MinionsDatabase.inMemory()
        let log = GRDBAuditLog(database: database)
        for _ in 0..<4 { _ = try await log.append(Self.draft()) }
        try Self.dropTriggers(database)
        let zeros = String(repeating: "0", count: 64)
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE audit_entries SET prev_hash = ? WHERE seq = 2", arguments: [zeros])
        }
        #expect(try await log.verify().firstBreak == AuditBreak(sequence: 2, reason: .brokenLink))
    }

    @Test func tamperingWithAnEntrysOwnHashIsDetected() async throws {
        let database = try MinionsDatabase.inMemory()
        let log = GRDBAuditLog(database: database)
        for _ in 0..<4 { _ = try await log.append(Self.draft()) }
        try Self.dropTriggers(database)
        let zeros = String(repeating: "0", count: 64)
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE audit_entries SET hash = ? WHERE seq = 3", arguments: [zeros])
        }
        #expect(try await log.verify().firstBreak == AuditBreak(sequence: 3, reason: .hashMismatch))
    }

    @Test func anUnreadableRowIsReportedAsMalformed() async throws {
        let database = try MinionsDatabase.inMemory()
        let log = GRDBAuditLog(database: database)
        for _ in 0..<3 { _ = try await log.append(Self.draft()) }
        try Self.dropTriggers(database)
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE audit_entries SET action = 'not_an_action' WHERE seq = 2")
        }
        #expect(try await log.verify().firstBreak == AuditBreak(sequence: 2, reason: .malformed))
        await #expect(throws: AuditError.self) {
            try await log.entries(matching: .all, before: nil, limit: 10)
        }
    }

    @Test func deletingAMiddleRowIsDetected() async throws {
        let database = try MinionsDatabase.inMemory()
        let log = GRDBAuditLog(database: database)
        for _ in 0..<5 { _ = try await log.append(Self.draft()) }
        try Self.dropTriggers(database)
        try await database.writer.write { try $0.execute(sql: "DELETE FROM audit_entries WHERE seq = 3") }
        let result = try await log.verify()
        #expect(result.firstBreak == AuditBreak(sequence: 4, reason: .gap))
        #expect(result.entryCount == 4)
    }

    @Test func deletingTheNewestRowShowsInTheHead() async throws {
        let database = try MinionsDatabase.inMemory()
        let log = GRDBAuditLog(database: database)
        for _ in 0..<3 { _ = try await log.append(Self.draft()) }
        let before = try await log.head()
        try Self.dropTriggers(database)
        try await database.writer.write { try $0.execute(sql: "DELETE FROM audit_entries WHERE seq = 3") }
        #expect(try await log.verify().isIntact, "a chain cannot see a missing tail by itself")
        #expect(try await log.head() != before, "but the head recorded elsewhere does")
    }

    // MARK: Concurrency and persistence

    @Test func concurrentAppendsProduceOneUnbrokenChain() async throws {
        let url = Self.tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let database = try MinionsDatabase(url: url.appendingPathComponent("minions.sqlite"))
        // Several log values over one database, as separate subsystems would hold.
        let logs = (0..<4).map { _ in GRDBAuditLog(database: database) }
        let count = 200
        let sequences = try await withThrowingTaskGroup(of: Int64.self) { group in
            for i in 0..<count {
                let log = logs[i % logs.count]
                group.addTask {
                    try await log.append(Self.draft(.toolCall, ["i": .int(Int64(i))])).sequence
                }
            }
            var out: [Int64] = []
            for try await seq in group { out.append(seq) }
            return out
        }
        #expect(sequences.sorted() == Array(1...Int64(count)))
        let result = try await logs[0].verify()
        #expect(result.entryCount == Int64(count))
        #expect(result.firstBreak == nil)
    }

    @Test func theChainVerifiesAfterReopeningAFileDatabase() async throws {
        let folder = Self.tempURL()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("minions.sqlite")
        var head: AuditHead
        do {
            let log = GRDBAuditLog(database: try MinionsDatabase(url: url))
            for i in 0..<5 { _ = try await log.append(Self.draft(.runStarted, ["i": .int(Int64(i))])) }
            head = try await log.head()
        }
        let reopened = GRDBAuditLog(database: try MinionsDatabase(url: url))
        #expect(try await reopened.head() == head)
        #expect(try await reopened.verify().isIntact)
        // Appending after a reopen continues the same chain.
        let next = try await reopened.append(Self.draft(.runFinished))
        #expect(next.sequence == 6)
        #expect(next.previousHash == head.hash)
        #expect(try await reopened.verify().isIntact)
    }

    // MARK: Composing with another write

    @Test func staticAppendJoinsTheCallersTransaction() async throws {
        let database = try MinionsDatabase.inMemory()
        let log = GRDBAuditLog(database: database)
        struct Boom: Error {}
        await #expect(throws: Boom.self) {
            try await database.writer.write { db in
                _ = try GRDBAuditLog.append(try Self.draft(.taskCreated), in: db)
                throw Boom()
            }
        }
        #expect(try await log.head().entryCount == 0, "rolled back with the caller's transaction")
        let entry = try await database.writer.write { db in
            _ = try GRDBAuditLog.append(try Self.draft(.taskCreated), in: db)
            return try GRDBAuditLog.append(try Self.draft(.taskMoved), in: db)
        }
        #expect(entry.sequence == 2)
        #expect(try await log.verify().isIntact)
    }

    // MARK: Export

    @Test func exportWritesAVerifiableFileAndRefusesToOverwrite() async throws {
        let folder = Self.tempURL()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let log = GRDBAuditLog(database: try .inMemory())
        for i in 0..<4 {
            _ = try await log.append(Self.draft(.modelCall, ["text": .string("Ünï \(i) \"q\"\n")]))
        }
        let url = folder.appendingPathComponent("audit.jsonl")
        let head = try await log.export(to: url)
        #expect(head.entryCount == 4)
        let data = try Data(contentsOf: url)
        let result = try AuditChain.verifyExport(data)
        #expect(result.isIntact)
        #expect(result.entryCount == 4)
        #expect(result.head == head.hash)
        let permissions =
            try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
        await #expect(throws: AuditError.exportDestinationExists) {
            try await log.export(to: url)
        }
        let tampered = Data(
            String(decoding: data, as: UTF8.self).replacingOccurrences(of: "model_call", with: "tool_call")
                .utf8
        )
        #expect(try AuditChain.verifyExport(tampered).firstBreak?.sequence == 1)
    }
}
