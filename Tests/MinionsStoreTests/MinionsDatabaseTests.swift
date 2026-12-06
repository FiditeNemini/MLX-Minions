import Foundation
import GRDB
import Testing

@testable import MinionsStore

@Suite struct MinionsDatabaseTests {
    @Test func inMemoryDatabaseMigrates() throws {
        let database = try MinionsDatabase.inMemory()
        let applied = try database.writer.read { try MinionsDatabase.migrator.appliedIdentifiers($0) }
        let pending = try database.writer.read { try MinionsDatabase.migrator.hasCompletedMigrations($0) }
        #expect(pending)
        #expect(applied.count == MinionsDatabase.migrator.migrations.count)
    }

    @Test func reopeningAFileDatabaseKeepsItsData() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("minions-db-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("nested/minions.sqlite")

        do {
            let database = try MinionsDatabase(url: url)
            try database.writer.write { db in
                try db.execute(sql: "CREATE TABLE probe (value TEXT NOT NULL)")
                try db.execute(sql: "INSERT INTO probe (value) VALUES (?)", arguments: ["kept"])
            }
        }
        let reopened = try MinionsDatabase(url: url)
        let value = try reopened.writer.read { try String.fetchOne($0, sql: "SELECT value FROM probe") }
        #expect(value == "kept")
        let foreignKeys = try reopened.writer.read { try Bool.fetchOne($0, sql: "PRAGMA foreign_keys") }
        #expect(foreignKeys == true)
    }
}
