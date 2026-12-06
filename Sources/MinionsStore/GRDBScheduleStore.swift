import Foundation
import GRDB
import MinionsCore
import MinionsEngine

/// Schedules in SQLite (RT-020).
public struct GRDBScheduleStore: ScheduleStore {
    let database: MinionsDatabase

    public init(database: MinionsDatabase) { self.database = database }

    public func schedules() async throws -> [Schedule] {
        let all = try await database.writer.read { db in
            try String.fetchAll(db, sql: "SELECT record FROM schedules").map { text in
                guard let schedule = try? JSONDecoder().decode(Schedule.self, from: Data(text.utf8)) else {
                    throw TaskStoreError.corrupt("schedules")
                }
                return schedule
            }
        }
        return all.sorted { a, b in
            switch (a.nextRun, b.nextRun) {
            case (let x?, let y?): x < y
            case (.some, nil): true
            case (nil, .some): false
            case (nil, nil): a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
        }
    }

    public func save(_ schedule: Schedule, now: Date, calendar: Calendar) async throws -> Schedule {
        if let problem = schedule.problems.first { throw TaskStoreError.invalid(problem) }
        var stored = schedule
        stored.name = schedule.name.trimmingCharacters(in: .whitespacesAndNewlines)
        stored.nextRun = stored.enabled ? stored.cadence.next(after: now, calendar: calendar) : nil
        if stored.enabled && stored.nextRun == nil {
            throw TaskStoreError.invalid("That time has already passed.")
        }
        try await put(stored)
        return stored
    }

    public func put(_ schedule: Schedule) async throws {
        let json = String(decoding: try JSONEncoder().encode(schedule), as: UTF8.self)
        let id = schedule.id.uuidString
        try await database.writer.write { db in
            try db.execute(
                sql:
                    "INSERT INTO schedules (id, record) VALUES (?, ?) ON CONFLICT(id) DO UPDATE SET record = excluded.record",
                arguments: [id, json]
            )
        }
    }

    public func delete(id: UUID) async throws {
        try await database.writer.write { db in
            try db.execute(sql: "DELETE FROM schedules WHERE id = ?", arguments: [id.uuidString])
        }
    }
}
