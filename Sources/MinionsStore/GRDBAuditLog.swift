import Foundation
import GRDB
import MinionsCore
import MinionsEngine

/// The audit log on the app's SQLite database (ST-007). Every append reads the chain's tail and
/// inserts the next entry inside one GRDB write transaction, and GRDB runs write transactions one
/// at a time, so concurrent appends (even from several `GRDBAuditLog` values over one database)
/// produce one unbroken chain.
public actor GRDBAuditLog: AuditLog {
    private let database: MinionsDatabase
    private var redactor: AuditRedactor
    private let now: @Sendable () -> Date

    /// `now` is injectable so tests can pin timestamps.
    public init(database: MinionsDatabase, now: @escaping @Sendable () -> Date = { Date() }) {
        self.database = database
        self.redactor = AuditRedactor()
        self.now = now
    }

    // MARK: AuditLog

    @discardableResult
    public func append(_ draft: AuditDraft) async throws -> AuditEntry {
        let redactor = self.redactor
        let at = now()
        return try await database.writer.write { db in
            try Self.append(draft, at: at, redactor: redactor, in: db)
        }
    }

    public func entries(
        matching filter: AuditFilter,
        before: Int64?,
        limit: Int
    ) async throws -> [AuditEntry] {
        try await database.writer.read { db in
            var clauses: [String] = []
            var arguments = StatementArguments()
            if let taskID = filter.taskID {
                clauses.append("task_id = ?")
                arguments += [taskID.uuidString]
            }
            if let action = filter.action {
                clauses.append("action = ?")
                arguments += [action.rawValue]
            }
            if let outcome = filter.outcome {
                clauses.append("outcome = ?")
                arguments += [outcome.rawValue]
            }
            if let agentID = filter.agentID {
                clauses.append("actor_agent_id = ?")
                arguments += [agentID.uuidString]
            }
            if let before {
                clauses.append("seq < ?")
                arguments += [before]
            }
            let whereClause = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")
            arguments += [Int64(min(max(limit, 1), 1000))]
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT * FROM audit_entries\(whereClause) ORDER BY seq DESC LIMIT ?",
                arguments: arguments
            )
            return try rows.map(Self.decode)
        }
    }

    public func head() async throws -> AuditHead {
        try await database.writer.read { db in
            let count = try Int64.fetchOne(db, sql: "SELECT count(*) FROM audit_entries") ?? 0
            return AuditHead(entryCount: count, hash: try Self.tail(in: db).hash)
        }
    }

    public func verify() async throws -> AuditVerification {
        try await database.writer.read { db in
            var verifier = AuditChainVerifier()
            let cursor = try Row.fetchCursor(db, sql: "SELECT * FROM audit_entries ORDER BY seq")
            while let row = try cursor.next() {
                if let entry = try? Self.decode(row) {
                    verifier.consume(entry)
                } else {
                    verifier.consumeMalformed(sequence: row["seq"])
                }
            }
            return verifier.result
        }
    }

    public func export(to url: URL) async throws -> AuditHead {
        let (lines, head) = try await database.writer.read { db -> ([Data], AuditHead) in
            var lines: [Data] = []
            let cursor = try Row.fetchCursor(db, sql: "SELECT * FROM audit_entries ORDER BY seq")
            while let row = try cursor.next() {
                lines.append(try AuditChain.exportLine(try Self.decode(row)))
            }
            return (lines, AuditHead(entryCount: Int64(lines.count), hash: try Self.tail(in: db).hash))
        }
        // O_EXCL: never overwrite; 0600: the trail is the owner's.
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else {
            if errno == EEXIST { throw AuditError.exportDestinationExists }
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        for line in lines {
            try handle.write(contentsOf: line)
            try handle.write(contentsOf: Data([UInt8(ascii: "\n")]))
        }
        try handle.synchronize()
        try handle.close()
        return head
    }

    public func registerSecret(_ secret: String) {
        redactor.register(secret)
    }

    // MARK: Composable writes

    /// Appends inside the caller's transaction, so a task transition and its audit entry commit
    /// or roll back together. The caller must already be in a write (`writer.write { db in ... }`).
    public static func append(
        _ draft: AuditDraft,
        at date: Date = Date(),
        redactor: AuditRedactor = AuditRedactor(),
        in db: Database
    ) throws -> AuditEntry {
        let (lastSequence, lastHash) = try tail(in: db)
        let sequence = lastSequence + 1
        if let parent = draft.parentSequence, parent < 1 || parent >= sequence {
            throw AuditError.invalidParent(parent)
        }
        var sealedDraft = draft
        sealedDraft.detail = try redactor.redact(draft.detail)
        let entry = AuditChain.seal(
            sealedDraft,
            sequence: sequence,
            timestampMs: Int64((date.timeIntervalSince1970 * 1000).rounded(.down)),
            previousHash: lastHash
        )
        var agentID: String?
        var agentName: String?
        let kind: String
        switch entry.actor {
        case .user: kind = "user"
        case .system: kind = "system"
        case .agent(let id, let name):
            kind = "agent"
            agentID = id.uuidString
            agentName = name
        }
        let detail = try JSONEncoder.sorted.encode(entry.detail)
        try db.execute(
            sql: """
                INSERT INTO audit_entries
                    (seq, at_ms, actor_kind, actor_agent_id, actor_agent_name, task_id, parent_seq,
                     action, outcome, detail, prev_hash, hash)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                entry.sequence, entry.timestampMs, kind, agentID, agentName, entry.taskID?.uuidString,
                entry.parentSequence, entry.action.rawValue, entry.outcome.rawValue,
                String(decoding: detail, as: UTF8.self), entry.previousHash.hex, entry.hash.hex,
            ]
        )
        return entry
    }

    // MARK: Reading rows

    /// The newest entry's sequence and hash; (0, genesis) when empty.
    private static func tail(in db: Database) throws -> (sequence: Int64, hash: AuditHash) {
        guard
            let row = try Row.fetchOne(
                db,
                sql: "SELECT seq, hash FROM audit_entries ORDER BY seq DESC LIMIT 1"
            )
        else { return (0, .genesis) }
        let seq: Int64 = row["seq"]
        guard let hash = AuditHash(hex: row["hash"]) else {
            throw AuditError.malformedRow(sequence: seq, field: "hash")
        }
        return (seq, hash)
    }

    /// Decodes a stored row, validating every field; anything unreadable is an error, never a
    /// guess.
    static func decode(_ row: Row) throws -> AuditEntry {
        let seq: Int64 = row["seq"]
        func bad(_ field: String) -> AuditError { .malformedRow(sequence: seq, field: field) }

        let kind: String = row["actor_kind"]
        let actor: AuditActor
        switch kind {
        case "user": actor = .user
        case "system": actor = .system
        case "agent":
            guard let idText: String = row["actor_agent_id"], let id = UUID(uuidString: idText),
                let name: String = row["actor_agent_name"]
            else { throw bad("actor") }
            actor = .agent(id: id, name: name)
        default: throw bad("actor")
        }
        var taskID: UUID?
        if let text: String = row["task_id"] {
            guard let id = UUID(uuidString: text) else { throw bad("task") }
            taskID = id
        }
        guard let action = AuditAction(rawValue: row["action"]) else { throw bad("action") }
        guard let outcome = AuditOutcome(rawValue: row["outcome"]) else { throw bad("outcome") }
        let detailText: String = row["detail"]
        guard let detail = try? JSONDecoder().decode(AuditDetail.self, from: Data(detailText.utf8)) else {
            throw bad("detail")
        }
        guard let previous = AuditHash(hex: row["prev_hash"]) else { throw bad("previous hash") }
        guard let hash = AuditHash(hex: row["hash"]) else { throw bad("hash") }
        return AuditEntry(
            sequence: seq,
            timestampMs: row["at_ms"],
            actor: actor,
            action: action,
            outcome: outcome,
            taskID: taskID,
            parentSequence: row["parent_seq"],
            detail: detail,
            previousHash: previous,
            hash: hash
        )
    }
}

extension JSONEncoder {
    fileprivate static var sorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
