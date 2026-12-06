import Foundation
import GRDB

/// Backup and restore (p8-backup, OP-003). A backup is a folder (the app zips it): a consistent
/// copy of the database made with SQLite's backup API while the app runs, the artifacts, the
/// user's Themes folder, and `backup.json`. Keychain secrets are not included. A restore is
/// checked, staged beside the data folder, and applied at the next launch before anything opens
/// the database; the data it replaces is kept, renamed, never deleted.
public enum Backup {
    public static let format = 1
    public static let manifestName = "backup.json"
    static let copiedFolders = [MinionsStores.artifactsFolderName, "Themes", "benchmarks"]

    public struct Manifest: Codable, Equatable, Sendable {
        public var format: Int
        public var createdAt: Date
        public var agents: Int
        public var tasks: Int
        public var artifacts: Int
        /// The schema migrations the copy has; a backup from a newer app has some this one lacks.
        public var migrations: [String]
    }

    public struct Problem: Error, Equatable, Sendable, LocalizedError {
        public var message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    // MARK: Backup

    /// Writes a backup of `dataDirectory` into the new folder `folder`.
    @discardableResult
    public static func write(dataDirectory: URL, to folder: URL) throws -> Manifest {
        let fm = FileManager.default
        let source = dataDirectory.appendingPathComponent(MinionsStores.databaseName)
        guard fm.fileExists(atPath: source.path) else {
            throw Problem("There is no database to back up yet.")
        }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent(MinionsStores.databaseName)
        // A normal connection (it only reads): a read-only one can't open a WAL database whose
        // shared-memory file isn't there (the app not running).
        let from = try DatabaseQueue(path: source.path)
        let to = try DatabaseQueue(path: copy.path)
        try from.backup(to: to)
        // One self-contained file: no -wal/-shm needed to read the copy.
        try to.writeWithoutTransaction { try $0.execute(sql: "PRAGMA journal_mode=DELETE") }
        try to.close()
        try from.close()
        for name in copiedFolders {
            let inData = dataDirectory.appendingPathComponent(name)
            if fm.fileExists(atPath: inData.path) {
                try fm.copyItem(at: inData, to: folder.appendingPathComponent(name))
            }
        }
        var manifest = try summary(of: copy)
        manifest.createdAt = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(manifest).write(to: folder.appendingPathComponent(manifestName))
        return manifest
    }

    // MARK: Check

    /// Reads a backup folder and proves it usable: the manifest, a database that passes SQLite's
    /// integrity check, no schema newer than this app's, and the counts the manifest promises.
    @discardableResult
    public static func check(_ folder: URL) throws -> Manifest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(manifestName)),
            let manifest = try? decoder.decode(Manifest.self, from: data)
        else { throw Problem("This isn't an MLX-Minions backup (no readable backup.json).") }
        guard manifest.format == format else {
            throw Problem(
                "This backup was made by a different version of MLX-Minions (format \(manifest.format))."
            )
        }
        let database = folder.appendingPathComponent(MinionsStores.databaseName)
        guard FileManager.default.fileExists(atPath: database.path) else {
            throw Problem("The backup has no database.")
        }
        let found = try summary(of: database)
        let known = Set(MinionsDatabase.migrator.migrations)
        if let newer = found.migrations.first(where: { !known.contains($0) }) {
            throw Problem(
                "This backup comes from a newer MLX-Minions (it has \(newer)). Update the app first."
            )
        }
        guard found.agents == manifest.agents, found.tasks == manifest.tasks,
            found.artifacts == manifest.artifacts
        else { throw Problem("The backup's database doesn't match its manifest.") }
        return manifest
    }

    static func summary(of database: URL) throws -> Manifest {
        var readOnly = Configuration()
        readOnly.readonly = true
        let queue = try DatabaseQueue(path: database.path, configuration: readOnly)
        defer { try? queue.close() }
        return try queue.read { db in
            guard try String.fetchOne(db, sql: "PRAGMA integrity_check") == "ok" else {
                throw Problem("The backup's database is damaged.")
            }
            func count(_ table: String) throws -> Int {
                guard try db.tableExists(table) else { return 0 }
                return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)") ?? 0
            }
            let migrations =
                try db.tableExists("grdb_migrations")
                ? try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
                : []
            return Manifest(
                format: format,
                createdAt: Date(timeIntervalSince1970: 0),
                agents: try count("agents"),
                tasks: try count("tasks"),
                artifacts: try count("artifacts"),
                migrations: migrations
            )
        }
    }

    // MARK: Restore

    static func pending(_ dataDirectory: URL) -> URL {
        dataDirectory.deletingLastPathComponent()
            .appendingPathComponent(dataDirectory.lastPathComponent + ".restore-pending", isDirectory: true)
    }

    public static func hasPendingRestore(dataDirectory: URL) -> Bool {
        FileManager.default.fileExists(atPath: pending(dataDirectory).path)
    }

    /// Checks `backup` and copies it beside the data folder, to be applied at the next launch.
    public static func stageRestore(from backup: URL, dataDirectory: URL) throws {
        try check(backup)
        let fm = FileManager.default
        let staged = pending(dataDirectory)
        if fm.fileExists(atPath: staged.path) { try fm.removeItem(at: staged) }
        try fm.copyItem(at: backup, to: staged)
    }

    /// At launch, before the stores open: if a restore is staged, the data folder is renamed
    /// "<name> before restore <stamp>" and the backup takes its place. Returns where the old data
    /// was kept, or nil when nothing was staged. A staged copy that no longer checks out is left
    /// alone and the error says why.
    @discardableResult
    public static func applyPendingRestore(dataDirectory: URL, stamp: String) throws -> URL? {
        let fm = FileManager.default
        let staged = pending(dataDirectory)
        guard fm.fileExists(atPath: staged.path) else { return nil }
        try check(staged)
        let parent = dataDirectory.deletingLastPathComponent()
        var kept = parent.appendingPathComponent("\(dataDirectory.lastPathComponent) before restore \(stamp)")
        var n = 2
        while fm.fileExists(atPath: kept.path) {
            kept = parent.appendingPathComponent(
                "\(dataDirectory.lastPathComponent) before restore \(stamp) (\(n))"
            )
            n += 1
        }
        if fm.fileExists(atPath: dataDirectory.path) { try fm.moveItem(at: dataDirectory, to: kept) }
        try fm.moveItem(at: staged, to: dataDirectory)
        try? fm.removeItem(at: dataDirectory.appendingPathComponent(manifestName))
        return kept
    }

    // MARK: Reset (p8-reset, OP-004)

    static func resetMarker(_ dataDirectory: URL) -> URL {
        dataDirectory.deletingLastPathComponent()
            .appendingPathComponent(dataDirectory.lastPathComponent + ".reset-pending")
    }

    public static func hasPendingReset(dataDirectory: URL) -> Bool {
        FileManager.default.fileExists(atPath: resetMarker(dataDirectory).path)
    }

    /// Asks for a reset at the next launch (a staged restore is dropped: the user chose this last).
    public static func stageReset(dataDirectory: URL) throws {
        try? FileManager.default.removeItem(at: pending(dataDirectory))
        try Data("reset".utf8).write(to: resetMarker(dataDirectory))
    }

    public static func cancelReset(dataDirectory: URL) {
        try? FileManager.default.removeItem(at: resetMarker(dataDirectory))
    }

    /// At launch, before the stores open: moves the data folder to the Trash (recoverable) when a
    /// reset was asked for. Returns where it went, or nil when none was asked for.
    @discardableResult
    public static func applyPendingReset(
        dataDirectory: URL,
        trash: (URL) throws -> URL? = { url in
            var out: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &out)
            return out as URL?
        }
    ) throws -> URL? {
        let marker = resetMarker(dataDirectory)
        guard FileManager.default.fileExists(atPath: marker.path) else { return nil }
        try FileManager.default.removeItem(at: marker)
        guard FileManager.default.fileExists(atPath: dataDirectory.path) else { return nil }
        return try trash(dataDirectory) ?? dataDirectory
    }
}
