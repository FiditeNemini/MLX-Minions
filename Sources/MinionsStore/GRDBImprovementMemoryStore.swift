import Foundation
import GRDB
import MinionsCore
import MinionsEngine

/// SE-001 (D-082): improvement memory in SQLite. Attempts are appended; only a pending attempt's
/// decision changes, once.
public struct GRDBImprovementMemoryStore: ImprovementMemoryStore {
    let database: MinionsDatabase
    let now: @Sendable () -> Date

    public init(database: MinionsDatabase, now: @escaping @Sendable () -> Date = { Date() }) {
        self.database = database
        self.now = now
    }

    public func record(_ attempts: [NewImprovementAttempt]) async throws -> [UUID] {
        for attempt in attempts { try Self.validate(attempt) }
        let stamp = now().timeIntervalSince1970
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try await database.writer.write { db in
            var ids: [UUID] = []
            for (offset, attempt) in attempts.enumerated() {
                // Later attempts of one call sort after earlier ones.
                let time = stamp + Double(offset) * 0.001
                let cause = attempt.rootCause.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = ImprovementMemory.key(cause)
                let found = try String.fetchOne(
                    db,
                    sql: """
                        SELECT id FROM improvement_hypotheses
                        WHERE scope_kind = ? AND scope_key = ? AND cause_key = ?
                        """,
                    arguments: [attempt.scope.kind, attempt.scope.key, key]
                )
                let hypothesis = found ?? UUID().uuidString
                if found == nil {
                    try db.execute(
                        sql: """
                            INSERT INTO improvement_hypotheses
                                (id, scope_kind, scope_key, cause_key, root_cause, status, created_at, updated_at)
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                            """,
                        arguments: [
                            hypothesis, attempt.scope.kind, attempt.scope.key, key, cause,
                            HypothesisStatus.open.rawValue, time, time,
                        ]
                    )
                } else {
                    try db.execute(
                        sql: "UPDATE improvement_hypotheses SET updated_at = ? WHERE id = ?",
                        arguments: [time, hypothesis]
                    )
                }
                let id = attempt.id ?? UUID()
                try db.execute(
                    sql: """
                        INSERT INTO improvement_attempts
                            (id, hypothesis_id, target, change, prediction, observed, decision, provenance, created_at)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        id.uuidString, hypothesis, attempt.target.rawValue,
                        attempt.change.trimmingCharacters(in: .whitespacesAndNewlines),
                        String(decoding: try encoder.encode(attempt.prediction), as: UTF8.self),
                        String(decoding: try encoder.encode(attempt.observed), as: UTF8.self),
                        attempt.decision.rawValue,
                        String(decoding: try encoder.encode(attempt.provenance), as: UTF8.self),
                        time,
                    ]
                )
                ids.append(id)
            }
            return ids
        }
    }

    public func decide(attemptID: UUID, _ decision: ImprovementDecision) async throws {
        guard decision == .accepted || decision == .rejected else {
            throw TaskStoreError.invalid("A decision is accepted or rejected.")
        }
        let stamp = now().timeIntervalSince1970
        try await database.writer.write { db in
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: "SELECT hypothesis_id, decision FROM improvement_attempts WHERE id = ?",
                    arguments: [attemptID.uuidString]
                )
            else { throw TaskStoreError.invalid("That improvement attempt isn't in the memory.") }
            guard (row["decision"] as String) == ImprovementDecision.pending.rawValue else {
                throw TaskStoreError.invalid("That improvement attempt was already decided.")
            }
            try db.execute(
                sql: "UPDATE improvement_attempts SET decision = ?, decided_at = ? WHERE id = ?",
                arguments: [decision.rawValue, stamp, attemptID.uuidString]
            )
            let hypothesis: String = row["hypothesis_id"]
            if decision == .accepted {
                try db.execute(
                    sql: "UPDATE improvement_hypotheses SET status = ?, updated_at = ? WHERE id = ?",
                    arguments: [HypothesisStatus.confirmed.rawValue, stamp, hypothesis]
                )
            } else {
                try db.execute(
                    sql: "UPDATE improvement_hypotheses SET updated_at = ? WHERE id = ?",
                    arguments: [stamp, hypothesis]
                )
            }
        }
    }

    public func memory(scope: ImprovementScope, limit: Int) async throws -> [ImprovementMemoryEntry] {
        let decoder = JSONDecoder()
        return try await database.writer.read { db in
            let hypotheses = try Row.fetchAll(
                db,
                sql: """
                    SELECT * FROM improvement_hypotheses WHERE scope_kind = ? AND scope_key = ?
                    ORDER BY updated_at DESC LIMIT ?
                    """,
                arguments: [scope.kind, scope.key, max(0, min(limit, 500))]
            )
            return try hypotheses.map { row in
                let id: String = row["id"]
                guard let uuid = UUID(uuidString: id),
                    let status = HypothesisStatus(rawValue: row["status"])
                else { throw TaskStoreError.corrupt("improvement_hypotheses") }
                let attempts = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM improvement_attempts WHERE hypothesis_id = ?
                        ORDER BY created_at DESC LIMIT 20
                        """,
                    arguments: [id]
                ).map { a in
                    guard let attemptID = UUID(uuidString: a["id"]),
                        let target = ImprovementTarget(rawValue: a["target"]),
                        let decision = ImprovementDecision(rawValue: a["decision"]),
                        let prediction = try? decoder.decode(
                            ImprovementPrediction.self,
                            from: Data((a["prediction"] as String).utf8)
                        ),
                        let observed = try? decoder.decode(
                            ImprovementObservation.self,
                            from: Data((a["observed"] as String).utf8)
                        ),
                        let provenance = try? decoder.decode(
                            ImprovementProvenance.self,
                            from: Data((a["provenance"] as String).utf8)
                        )
                    else { throw TaskStoreError.corrupt("improvement_attempts") }
                    return ImprovementAttemptRecord(
                        id: attemptID,
                        target: target,
                        change: a["change"],
                        prediction: prediction,
                        observed: observed,
                        decision: decision,
                        provenance: provenance,
                        createdAt: Date(timeIntervalSince1970: a["created_at"])
                    )
                }
                return ImprovementMemoryEntry(
                    hypothesis: ImprovementHypothesis(
                        id: uuid,
                        scope: scope,
                        rootCause: row["root_cause"],
                        status: status,
                        updatedAt: Date(timeIntervalSince1970: row["updated_at"])
                    ),
                    attempts: attempts
                )
            }
        }
    }

    static func validate(_ attempt: NewImprovementAttempt) throws {
        let cause = attempt.rootCause.trimmingCharacters(in: .whitespacesAndNewlines)
        let change = attempt.change.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cause.isEmpty, !change.isEmpty else {
            throw TaskStoreError.invalid("An improvement attempt needs a cause and a change.")
        }
        guard cause.utf8.count <= ImprovementMemory.maxTextBytes,
            change.utf8.count <= ImprovementMemory.maxTextBytes
        else { throw TaskStoreError.tooLarge("An improvement attempt's text") }
        guard attempt.prediction.expectFixed.count <= 100,
            attempt.observed.fixed.count <= 100, attempt.observed.broken.count <= 100
        else { throw TaskStoreError.tooLarge("An improvement attempt's case lists") }
    }

    // MARK: Evidence (SE-002)

    public func addEvidence(_ evidence: [ImprovementEvidence]) async throws -> Int {
        for e in evidence where e.count < 1 {
            throw TaskStoreError.invalid("Evidence counts start at 1 (\(e.kind.rawValue)).")
        }
        return try await database.writer.write { db in
            var added = 0
            for e in evidence {
                let existing = try String.fetchOne(
                    db,
                    sql: """
                        SELECT id FROM improvement_evidence
                        WHERE scope_kind = ? AND scope_key = ? AND kind = ? AND task_id = ?
                        """,
                    arguments: [e.scope.kind, e.scope.key, e.kind.rawValue, e.taskID.uuidString]
                )
                if let existing {
                    try db.execute(
                        sql: "UPDATE improvement_evidence SET count = ?, observed_at = ? WHERE id = ?",
                        arguments: [e.count, e.observedAt.timeIntervalSince1970, existing]
                    )
                } else {
                    try db.execute(
                        sql: """
                            INSERT INTO improvement_evidence
                                (id, scope_kind, scope_key, kind, task_id, count, observed_at, hypothesis_id)
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                            """,
                        arguments: [
                            e.id.uuidString, e.scope.kind, e.scope.key, e.kind.rawValue, e.taskID.uuidString,
                            e.count, e.observedAt.timeIntervalSince1970, e.hypothesisID?.uuidString,
                        ]
                    )
                    added += 1
                }
            }
            return added
        }
    }

    public func evidence(scope: ImprovementScope, limit: Int) async throws -> [ImprovementEvidence] {
        try await database.writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT * FROM improvement_evidence WHERE scope_kind = ? AND scope_key = ?
                    ORDER BY observed_at DESC, rowid DESC LIMIT ?
                    """,
                arguments: [scope.kind, scope.key, max(0, limit)]
            ).compactMap { row -> ImprovementEvidence? in
                guard let id = UUID(uuidString: row["id"]), let task = UUID(uuidString: row["task_id"]),
                    let kind = ProblemKind(rawValue: row["kind"]),
                    let scope = ImprovementScope(kind: row["scope_kind"], key: row["scope_key"])
                else { return nil }
                return ImprovementEvidence(
                    id: id,
                    scope: scope,
                    kind: kind,
                    taskID: task,
                    count: row["count"],
                    observedAt: Date(timeIntervalSince1970: row["observed_at"]),
                    hypothesisID: (row["hypothesis_id"] as String?).flatMap(UUID.init(uuidString:))
                )
            }
        }
    }

    // MARK: Proposals (SE-006)

    public func addProposal(_ proposal: ImproverProposal) async throws {
        guard proposal.cause.utf8.count <= ImproverProposal.maxCauseBytes,
            proposal.change.utf8.count <= ImproverProposal.maxCauseBytes,
            proposal.instructions.utf8.count <= ImproverProposal.maxInstructionsBytes
        else { throw TaskStoreError.invalid("The proposal is too long.") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let record = String(decoding: try encoder.encode(proposal), as: UTF8.self)
        try await database.writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO improver_proposals (id, agent_id, status, record, created_at)
                    VALUES (?, ?, ?, ?, ?)
                    """,
                arguments: [
                    proposal.id.uuidString, proposal.agentID.uuidString, proposal.status.rawValue, record,
                    proposal.createdAt.timeIntervalSince1970,
                ]
            )
        }
    }

    public func proposals(agentID: UUID, status: ProposalStatus?) async throws -> [ImproverProposal] {
        let decoder = JSONDecoder()
        return try await database.writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT status, record FROM improver_proposals
                    WHERE agent_id = ? AND (? IS NULL OR status = ?)
                    ORDER BY created_at DESC, rowid DESC
                    """,
                arguments: [agentID.uuidString, status?.rawValue, status?.rawValue]
            ).compactMap { row -> ImproverProposal? in
                guard
                    var proposal = try? decoder.decode(
                        ImproverProposal.self,
                        from: Data((row["record"] as String).utf8)
                    ),
                    let current = ProposalStatus(rawValue: row["status"])
                else { return nil }
                proposal.status = current
                return proposal
            }
        }
    }

    public func setProposalStatus(id: UUID, _ status: ProposalStatus) async throws {
        try await database.writer.write { db in
            try db.execute(
                sql: "UPDATE improver_proposals SET status = ? WHERE id = ?",
                arguments: [status.rawValue, id.uuidString]
            )
            guard db.changesCount == 1 else {
                throw TaskStoreError.invalid("That proposal no longer exists.")
            }
        }
    }

    // MARK: Feedback shared with the Improver (D-099)

    public func addFeedback(_ note: FeedbackNote) async throws {
        let text = note.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= FeedbackNote.maxBytes, note.kind.utf8.count <= 40 else {
            throw TaskStoreError.invalid("The feedback is empty or longer than 8 KiB.")
        }
        var stored = note
        stored.text = text
        let record = try Self.json(stored)
        try await database.writer.write { db in
            try db.execute(
                sql: "INSERT INTO improver_feedback (id, record, created_at) VALUES (?, ?, ?)",
                arguments: [note.id.uuidString, record, note.createdAt.timeIntervalSince1970]
            )
        }
    }

    public func feedback(limit: Int) async throws -> [FeedbackNote] {
        let decoder = JSONDecoder()
        return try await database.writer.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT record FROM improver_feedback ORDER BY created_at DESC, rowid DESC LIMIT ?",
                arguments: [max(1, min(limit, 1000))]
            ).compactMap { try? decoder.decode(FeedbackNote.self, from: Data($0.utf8)) }
        }
    }

    public func deleteFeedback(id: UUID) async throws {
        try await database.writer.write { db in
            try db.execute(sql: "DELETE FROM improver_feedback WHERE id = ?", arguments: [id.uuidString])
        }
    }

    // MARK: Lessons (D-100)

    public func addLessons(_ lessons: [ImprovementLesson]) async throws {
        guard
            lessons.allSatisfy({
                !$0.text.isEmpty && $0.text.utf8.count <= ImprovementLesson.maxTextBytes + 4
            })
        else { throw TaskStoreError.invalid("A lesson is empty or too long.") }
        let rows = try lessons.map { ($0, try Self.json($0)) }
        try await database.writer.write { db in
            for (lesson, record) in rows {
                try db.execute(
                    sql: """
                        INSERT INTO improvement_lessons (id, scope_kind, scope_key, status, record, created_at)
                        VALUES (?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        lesson.id.uuidString, lesson.scope.kind, lesson.scope.key, lesson.status.rawValue,
                        record,
                        lesson.createdAt.timeIntervalSince1970,
                    ]
                )
            }
        }
    }

    public func lessons(scope: ImprovementScope, status: LessonStatus?) async throws -> [ImprovementLesson] {
        let decoder = JSONDecoder()
        return try await database.writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT status, record FROM improvement_lessons
                    WHERE scope_kind = ? AND scope_key = ? AND (? IS NULL OR status = ?)
                    ORDER BY created_at DESC, rowid DESC
                    """,
                arguments: [scope.kind, scope.key, status?.rawValue, status?.rawValue]
            ).compactMap { row -> ImprovementLesson? in
                guard
                    var lesson = try? decoder.decode(
                        ImprovementLesson.self,
                        from: Data((row["record"] as String).utf8)
                    ),
                    let current = LessonStatus(rawValue: row["status"])
                else { return nil }
                lesson.status = current
                return lesson
            }
        }
    }

    public func setLessonStatus(id: UUID, _ status: LessonStatus) async throws {
        try await database.writer.write { db in
            try db.execute(
                sql: "UPDATE improvement_lessons SET status = ? WHERE id = ?",
                arguments: [status.rawValue, id.uuidString]
            )
            guard db.changesCount == 1 else { throw TaskStoreError.invalid("That lesson no longer exists.") }
        }
    }

    // MARK: Training verdicts (SE-004, D-102)

    public func setTraceVerdict(taskID: UUID, _ verdict: TraceVerdict?) async throws {
        let at = now().timeIntervalSince1970
        try await database.writer.write { db in
            if let verdict {
                try db.execute(
                    sql: """
                        INSERT INTO trace_verdicts (task_id, verdict, decided_at) VALUES (?, ?, ?)
                        ON CONFLICT (task_id) DO UPDATE SET verdict = excluded.verdict, decided_at = excluded.decided_at
                        """,
                    arguments: [taskID.uuidString, verdict.rawValue, at]
                )
            } else {
                try db.execute(
                    sql: "DELETE FROM trace_verdicts WHERE task_id = ?",
                    arguments: [taskID.uuidString]
                )
            }
        }
    }

    public func traceVerdicts() async throws -> [UUID: TraceVerdict] {
        try await database.writer.read { db in
            var out: [UUID: TraceVerdict] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT task_id, verdict FROM trace_verdicts") {
                guard let id = UUID(uuidString: row["task_id"]),
                    let verdict = TraceVerdict(rawValue: row["verdict"])
                else { continue }
                out[id] = verdict
            }
            return out
        }
    }

    private static func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
}
