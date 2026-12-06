import Foundation
import GRDB
import MinionsCore
import MinionsEngine

/// Minions task history in SQLite (OP-010, D-051): insert-once by Minions' id, never edited.
public struct GRDBImportedHistoryStore: ImportedHistoryStore {
    let database: MinionsDatabase

    public init(database: MinionsDatabase) { self.database = database }

    public func importedTasks() async throws -> [ImportedTask] {
        try await database.writer.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT record FROM imported_tasks ORDER BY created_at DESC, rowid DESC"
            )
            .map { text in
                guard let task = try? JSONDecoder().decode(ImportedTask.self, from: Data(text.utf8)) else {
                    throw TaskStoreError.corrupt("imported_tasks")
                }
                return task
            }
        }
    }

    @discardableResult
    public func add(_ tasks: [ImportedTask]) async throws -> Int {
        let rows = try tasks.map {
            ($0.id, $0.createdAt, String(decoding: try JSONEncoder().encode($0), as: UTF8.self))
        }
        return try await database.writer.write { db in
            var added = 0
            for (id, created, json) in rows {
                try db.execute(
                    sql: "INSERT OR IGNORE INTO imported_tasks (id, created_at, record) VALUES (?, ?, ?)",
                    arguments: [id, created, json]
                )
                added += db.changesCount
            }
            return added
        }
    }
}
