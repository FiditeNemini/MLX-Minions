import Foundation
import GRDB
import MinionsCore
import MinionsEngine

/// Task templates in SQLite (RT-019).
public struct GRDBTemplateStore: TemplateStore {
    let database: MinionsDatabase

    public init(database: MinionsDatabase) { self.database = database }

    public func templates() async throws -> [TaskTemplate] {
        try await database.writer.read { db in
            try String.fetchAll(db, sql: "SELECT record FROM templates ORDER BY name COLLATE NOCASE").map {
                text in
                guard let template = try? JSONDecoder().decode(TaskTemplate.self, from: Data(text.utf8))
                else {
                    throw TaskStoreError.corrupt("templates")
                }
                return template
            }
        }
    }

    public func save(_ template: TaskTemplate) async throws {
        if let problem = template.problems.first { throw TaskStoreError.invalid(problem) }
        var stored = template
        stored.name = template.name.trimmingCharacters(in: .whitespacesAndNewlines)
        stored.updatedAt = Date()
        let json = String(decoding: try JSONEncoder().encode(stored), as: UTF8.self)
        let id = stored.id.uuidString
        let name = stored.name
        try await database.writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO templates (id, name, record) VALUES (?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET name = excluded.name, record = excluded.record
                    """,
                arguments: [id, name, json]
            )
        }
    }

    public func delete(id: UUID) async throws {
        try await database.writer.write { db in
            try db.execute(sql: "DELETE FROM templates WHERE id = ?", arguments: [id.uuidString])
        }
    }
}
