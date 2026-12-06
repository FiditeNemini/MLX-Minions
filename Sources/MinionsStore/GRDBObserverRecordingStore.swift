import Foundation
import GRDB
import MinionsCore
import MinionsEngine

/// Observer recordings in SQLite (OB-003, D-052): at most five definitions.
public struct GRDBObserverRecordingStore: ObserverRecordingStore {
    let database: MinionsDatabase

    public init(database: MinionsDatabase) { self.database = database }

    public func recordings() async throws -> [ObserverRecording] {
        try await database.writer.read { db in
            try String.fetchAll(db, sql: "SELECT record FROM observer_recordings").map { text in
                guard let r = try? JSONDecoder().decode(ObserverRecording.self, from: Data(text.utf8)) else {
                    throw TaskStoreError.corrupt("observer_recordings")
                }
                return r
            }.sorted { $0.from > $1.from }
        }
    }

    public func save(_ recording: ObserverRecording) async throws {
        if let problem = recording.problem { throw TaskStoreError.invalid(problem) }
        var stored = recording
        stored.name = recording.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let json = String(decoding: try JSONEncoder().encode(stored), as: UTF8.self)
        let id = stored.id.uuidString
        try await database.writer.write { db in
            let others =
                try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM observer_recordings WHERE id != ?",
                    arguments: [id]
                ) ?? 0
            guard others < ObserverRecording.maxCount else {
                throw TaskStoreError.invalid("Up to \(ObserverRecording.maxCount) recordings can be shared.")
            }
            try db.execute(
                sql: """
                    INSERT INTO observer_recordings (id, record) VALUES (?, ?)
                    ON CONFLICT(id) DO UPDATE SET record = excluded.record
                    """,
                arguments: [id, json]
            )
        }
    }

    public func delete(id: UUID) async throws {
        try await database.writer.write { db in
            try db.execute(sql: "DELETE FROM observer_recordings WHERE id = ?", arguments: [id.uuidString])
        }
    }
}
