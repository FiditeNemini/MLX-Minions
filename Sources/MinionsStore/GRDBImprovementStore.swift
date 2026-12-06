import Foundation
import GRDB
import MinionsCore
import MinionsEngine

/// Answer keys and agent versions in SQLite (self-improve, D-043). Versions are append-only.
public struct GRDBImprovementStore: ImprovementStore {
    let database: MinionsDatabase
    let now: @Sendable () -> Date

    public init(database: MinionsDatabase, now: @escaping @Sendable () -> Date = { Date() }) {
        self.database = database
        self.now = now
    }

    public func answerKey(agentID: UUID) async throws -> [AnswerKeyCase] {
        try await database.writer.read { db in
            guard
                let text = try String.fetchOne(
                    db,
                    sql: "SELECT cases FROM answer_keys WHERE agent_id = ?",
                    arguments: [agentID.uuidString]
                )
            else { return [] }
            guard text.utf8.count <= 1024 * 1024,
                let cases = try? JSONDecoder().decode([AnswerKeyCase].self, from: Data(text.utf8))
            else { throw TaskStoreError.corrupt("answer_keys") }
            return cases
        }
    }

    public func saveAnswerKey(agentID: UUID, cases: [AnswerKeyCase]) async throws {
        if !cases.isEmpty {
            do { try AnswerKeyCase.validate(cases) } catch {
                throw TaskStoreError.invalid(error.localizedDescription)
            }
        }
        let json = String(decoding: try JSONEncoder().encode(cases), as: UTF8.self)
        let stamp = now()
        try await database.writer.write { db in
            guard
                try Bool.fetchOne(
                    db,
                    sql: "SELECT 1 FROM agents WHERE id = ?",
                    arguments: [agentID.uuidString]
                ) == true
            else { throw TaskStoreError.invalid("No such agent.") }
            if cases.isEmpty {
                try db.execute(
                    sql: "DELETE FROM answer_keys WHERE agent_id = ?",
                    arguments: [agentID.uuidString]
                )
            } else {
                try db.execute(
                    sql: """
                        INSERT INTO answer_keys (agent_id, cases, updated_at) VALUES (?, ?, ?)
                        ON CONFLICT(agent_id) DO UPDATE SET cases = excluded.cases, updated_at = excluded.updated_at
                        """,
                    arguments: [agentID.uuidString, json, stamp]
                )
            }
        }
    }

    public func versions(agentID: UUID) async throws -> [AgentVersion] {
        try await database.writer.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT record FROM agent_versions WHERE agent_id = ? ORDER BY version DESC",
                arguments: [agentID.uuidString]
            ).map { text in
                guard let version = try? JSONDecoder().decode(AgentVersion.self, from: Data(text.utf8)) else {
                    throw TaskStoreError.corrupt("agent_versions")
                }
                return version
            }
        }
    }

    public func addVersion(_ draft: AgentVersionDraft) async throws -> AgentVersion {
        guard !draft.instructions.isEmpty, draft.instructions.utf8.count <= TaskLimits.maxInstructionsBytes
        else {
            throw TaskStoreError.invalid("The instructions are empty or too long.")
        }
        let stamp = now()
        return try await database.writer.write { db in
            let latest =
                try Int.fetchOne(
                    db,
                    sql: "SELECT MAX(version) FROM agent_versions WHERE agent_id = ?",
                    arguments: [draft.agentID.uuidString]
                ) ?? 0
            let version = AgentVersion(
                agentID: draft.agentID,
                version: latest + 1,
                instructions: draft.instructions,
                change: String(draft.change.prefix(500)),
                passed: draft.passed,
                total: draft.total,
                createdAt: stamp
            )
            let json = String(decoding: try JSONEncoder().encode(version), as: UTF8.self)
            try db.execute(
                sql: "INSERT INTO agent_versions (agent_id, version, record) VALUES (?, ?, ?)",
                arguments: [draft.agentID.uuidString, version.version, json]
            )
            return version
        }
    }
}
