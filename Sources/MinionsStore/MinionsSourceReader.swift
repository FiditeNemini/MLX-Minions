import Foundation
import GRDB
import MinionsEngine

/// Reads a Minions (Tauri) data folder for the importer (OP-010, D-051). Minions' database is
/// never opened in place: the file and its WAL are copied to a private temporary folder, the copy
/// is read, and the copy is removed. Minions' own lock file is not touched.
public enum MinionsSourceReader {
    public static let fileName = "minions.sqlite3"
    /// Minions' schema versions this reader knows.
    public static let knownVersions = 1...3

    /// `~/Library/Application Support/local.minions.desktop`.
    public static var defaultFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("local.minions.desktop", isDirectory: true)
    }

    public enum ReadError: Error, LocalizedError, Equatable {
        case notFound
        case newerVersion(Int)
        case unreadable(String)

        public var errorDescription: String? {
            switch self {
            case .notFound: "No Minions data was found there (looked for \(MinionsSourceReader.fileName))."
            case .newerVersion(let v):
                "That Minions data is from a newer Minions (schema \(v)) than this importer knows."
            case .unreadable(let why): "The Minions data couldn't be read: \(why)"
            }
        }
    }

    public static func read(folder: URL = defaultFolder) throws -> MinionsSource {
        let fm = FileManager.default
        let database = folder.appendingPathComponent(fileName)
        guard fm.fileExists(atPath: database.path) else { throw ReadError.notFound }
        let scratch = fm.temporaryDirectory.appendingPathComponent("minions-import-\(UUID().uuidString)")
        try fm.createDirectory(
            at: scratch,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? fm.removeItem(at: scratch) }
        for suffix in ["", "-wal", "-shm"] {
            let from = URL(fileURLWithPath: database.path + suffix)
            guard fm.fileExists(atPath: from.path) else { continue }
            try fm.copyItem(at: from, to: scratch.appendingPathComponent(fileName + suffix))
        }
        do {
            let queue = try DatabaseQueue(path: scratch.appendingPathComponent(fileName).path)
            defer { try? queue.close() }
            return try queue.read { db in
                let version = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
                guard version <= knownVersions.upperBound else { throw ReadError.newerVersion(version) }
                func bodies(_ table: String) throws -> [Data] {
                    guard try db.tableExists(table) else { return [] }
                    return try String.fetchAll(db, sql: "SELECT body FROM \(table)").map { Data($0.utf8) }
                }
                return MinionsSource(
                    agents: try bodies("agents"),
                    templates: try bodies("templates"),
                    schedules: try bodies("schedules"),
                    tasks: try bodies("tasks")
                )
            }
        } catch let error as ReadError {
            throw error
        } catch {
            throw ReadError.unreadable(String(error.localizedDescription.prefix(200)))
        }
    }
}
