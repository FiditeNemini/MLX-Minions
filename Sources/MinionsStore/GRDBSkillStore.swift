import Foundation
import GRDB
import MinionsCore
import MinionsEngine

/// Skills in SQLite (RT-018, D-047): `skills` names the current version, `skill_versions` keeps
/// every version (append-only, by trigger).
public struct GRDBSkillStore: SkillStore {
    let database: MinionsDatabase

    public init(database: MinionsDatabase) { self.database = database }

    public func skills() async throws -> [Skill] {
        try await database.writer.read { db in
            try String.fetchAll(
                db,
                sql: """
                    SELECT v.record FROM skills s
                    JOIN skill_versions v ON v.name = s.name AND v.version = s.version
                    ORDER BY s.name
                    """
            ).map(Self.decode)
        }
    }

    public func skill(name: String) async throws -> Skill? {
        try await database.writer.read { db in try Self.current(db, name: name) }
    }

    public func versions(name: String) async throws -> [Skill] {
        try await database.writer.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT record FROM skill_versions WHERE name = ? ORDER BY version DESC",
                arguments: [name]
            ).map(Self.decode)
        }
    }

    @discardableResult
    public func save(_ draft: SkillDraft) async throws -> Skill {
        let draft = draft.normalised
        if let problem = draft.problems.first { throw SkillError.invalid(problem) }
        return try await database.writer.write { db in
            if let current = try Self.current(db, name: draft.name), current.draft == draft { return current }
            // Versions continue after a delete: a name's history is never reused.
            let last =
                try Int.fetchOne(
                    db,
                    sql: "SELECT MAX(version) FROM skill_versions WHERE name = ?",
                    arguments: [draft.name]
                ) ?? 0
            let skill = Skill(draft, version: last + 1)
            let json = String(decoding: try JSONEncoder().encode(skill), as: UTF8.self)
            try db.execute(
                sql: "INSERT INTO skill_versions (name, version, record) VALUES (?, ?, ?)",
                arguments: [skill.name, skill.version, json]
            )
            try db.execute(
                sql: """
                    INSERT INTO skills (name, version) VALUES (?, ?)
                    ON CONFLICT(name) DO UPDATE SET version = excluded.version
                    """,
                arguments: [skill.name, skill.version]
            )
            return skill
        }
    }

    public func delete(name: String) async throws {
        try await database.writer.write { db in
            let users = try String.fetchAll(
                db,
                sql: """
                    SELECT name FROM agents
                    WHERE EXISTS (SELECT 1 FROM json_each(agents.skills) WHERE value = ?)
                    ORDER BY name
                    """,
                arguments: [name]
            )
            if !users.isEmpty { throw SkillError.inUse(skill: name, agents: users) }
            try db.execute(sql: "DELETE FROM skills WHERE name = ?", arguments: [name])
            if db.changesCount == 0 { throw SkillError.notFound(name) }
        }
    }

    private static func current(_ db: Database, name: String) throws -> Skill? {
        try String.fetchOne(
            db,
            sql: """
                SELECT v.record FROM skills s
                JOIN skill_versions v ON v.name = s.name AND v.version = s.version
                WHERE s.name = ?
                """,
            arguments: [name]
        ).map(decode)
    }

    private static func decode(_ text: String) throws -> Skill {
        guard let skill = try? JSONDecoder().decode(Skill.self, from: Data(text.utf8)) else {
            throw TaskStoreError.corrupt("skills")
        }
        return skill
    }
}
