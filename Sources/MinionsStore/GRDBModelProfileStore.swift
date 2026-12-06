import Foundation
import GRDB
import MinionsCore
import MinionsEngine

/// Model profiles in SQLite (RT-007, D-036). Versions are append-only: the table refuses updates
/// and deletes, and each save takes the next version for its model and type in one transaction.
public struct GRDBModelProfileStore: ModelProfileStore {
    let database: MinionsDatabase
    let now: @Sendable () -> Date

    public init(database: MinionsDatabase, now: @escaping @Sendable () -> Date = { Date() }) {
        self.database = database
        self.now = now
    }

    public func profiles() async throws -> [ModelProfile] {
        try await database.writer.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT profile FROM model_profiles ORDER BY created_at, model, task_type, version"
            ).map { text in
                guard text.utf8.count <= 64 * 1024,
                    let profile = try? JSONDecoder().decode(ModelProfile.self, from: Data(text.utf8))
                else { throw TaskStoreError.corrupt("model_profiles") }
                return profile
            }
        }
    }

    public func save(_ profile: ModelProfile) async throws -> ModelProfile {
        do { try profile.validate() } catch { throw TaskStoreError.invalid(error.localizedDescription) }
        let stamp = now()
        return try await database.writer.write { db in
            let latest =
                try Int.fetchOne(
                    db,
                    sql: "SELECT MAX(version) FROM model_profiles WHERE model = ? AND task_type = ?",
                    arguments: [profile.model, profile.taskType.rawValue]
                ) ?? 0
            var stored = profile
            stored.version = latest + 1
            stored.createdAt = stamp
            let json = String(decoding: try JSONEncoder().encode(stored), as: UTF8.self)
            try db.execute(
                sql: """
                    INSERT INTO model_profiles (model, task_type, version, profile, created_at)
                    VALUES (?, ?, ?, ?, ?)
                    """,
                arguments: [stored.model, stored.taskType.rawValue, stored.version, json, stamp]
            )
            return stored
        }
    }
}
