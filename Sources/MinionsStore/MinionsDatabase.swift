import Foundation
import GRDB

/// The app's one SQLite database: agents, tasks, steps, messages and grants, the audit hash chain,
/// the status outbox and artifact records. Every table is created by a migration registered in
/// `migrator`; each area owns its `Schema+<Area>.swift` file and never edits another area's tables.
///
/// Stores take a `MinionsDatabase` and expose two levels of API: protocol methods that open their
/// own transaction, and `static` functions taking a GRDB `Database` so a caller can compose several
/// writes (a task transition, its status event, its audit entry) in one transaction.
public struct MinionsDatabase: Sendable {
    public let writer: any DatabaseWriter

    /// Opens (creating if needed) the database file at `url` in WAL mode and migrates it.
    public init(url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        writer = try DatabasePool(path: url.path, configuration: Self.configuration())
        try Self.migrator.migrate(writer)
    }

    private init(writer: any DatabaseWriter) throws {
        self.writer = writer
        try Self.migrator.migrate(writer)
    }

    /// A private in-memory database, migrated. For tests and the stub backend.
    public static func inMemory() throws -> MinionsDatabase {
        try MinionsDatabase(writer: DatabaseQueue(configuration: configuration()))
    }

    static func configuration() -> Configuration {
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        return configuration
    }

    /// Migrations in registration order. Shipped migrations are never edited: add a new one.
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        TaskSchema.register(in: &migrator)
        AuditSchema.register(in: &migrator)
        OutboxSchema.register(in: &migrator)
        ArtifactSchema.register(in: &migrator)
        MessageSchema.register(in: &migrator)
        ImprovementMemorySchema.register(in: &migrator)
        return migrator
    }
}
