import Foundation
import GRDB
import MinionsCore
import MinionsEngine

/// ST-002: each task's workspace copy on the app database, one row per task, deleted with the
/// task. A copy is validated before it is written and again when it is read, so a row edited
/// behind the app's back can never widen what an apply may touch.
public struct GRDBWorkspaceCopyStore: WorkspaceCopyStore {
    private let database: MinionsDatabase
    private let now: @Sendable () -> Date

    public init(database: MinionsDatabase, now: @escaping @Sendable () -> Date = { Date() }) {
        self.database = database
        self.now = now
    }

    public func save(_ copy: WorkspaceCopy) async throws {
        try copy.validate()
        let stamp = now()
        try await database.writer.write { db in try Self.write(copy, at: stamp, in: db) }
    }

    public func copy(taskID: UUID) async throws -> WorkspaceCopy? {
        try await database.writer.read { db in try Self.fetch(taskID, in: db) }
    }

    @discardableResult
    public func update(
        taskID: UUID,
        _ change: @escaping @Sendable (inout WorkspaceCopy) throws -> Void
    ) async throws -> WorkspaceCopy? {
        let stamp = now()
        return try await database.writer.write { db in
            guard var copy = try Self.fetch(taskID, in: db) else { return nil }
            let before = copy
            try change(&copy)
            guard copy.taskID == taskID else {
                throw TaskStoreError.invalid("A copy cannot change its task.")
            }
            guard copy != before else { return copy }
            try copy.validate()
            try Self.write(copy, at: stamp, in: db)
            return copy
        }
    }

    public func delete(taskID: UUID) async throws {
        try await database.writer.write { db in
            try db.execute(
                sql: "DELETE FROM workspace_copies WHERE task_id = ?",
                arguments: [taskID.uuidString]
            )
        }
    }

    // MARK: Rows

    private static func write(_ copy: WorkspaceCopy, at stamp: Date, in db: Database) throws {
        let exists =
            try Int.fetchOne(db, sql: "SELECT 1 FROM tasks WHERE id = ?", arguments: [copy.taskID.uuidString])
            != nil
        guard exists else { throw TaskStoreError.taskNotFound(copy.taskID) }
        try db.execute(
            sql: """
                INSERT INTO workspace_copies (task_id, root, root_device, root_inode, revision, baseline,
                    files, warnings, applied, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (task_id) DO UPDATE SET
                    root = excluded.root, root_device = excluded.root_device,
                    root_inode = excluded.root_inode, revision = excluded.revision,
                    baseline = excluded.baseline, files = excluded.files, warnings = excluded.warnings,
                    applied = excluded.applied, updated_at = excluded.updated_at
                """,
            arguments: [
                copy.taskID.uuidString, copy.root,
                // SQLite integers are signed: the bit pattern round-trips.
                Int64(bitPattern: copy.rootDevice), Int64(bitPattern: copy.rootInode),
                copy.revision.uuidString, try json(copy.baseline), try json(copy.files),
                try json(copy.warnings), try json(copy.applied.sorted()), stamp.timeIntervalSince1970,
            ]
        )
    }

    private static func fetch(_ taskID: UUID, in db: Database) throws -> WorkspaceCopy? {
        guard
            let row = try Row.fetchOne(
                db,
                sql: "SELECT * FROM workspace_copies WHERE task_id = ?",
                arguments: [taskID.uuidString]
            )
        else { return nil }
        let revisionText: String = row["revision"]
        guard let revision = UUID(uuidString: revisionText) else {
            throw TaskStoreError.corrupt("workspace copy revision")
        }
        let device: Int64 = row["root_device"]
        let inode: Int64 = row["root_inode"]
        let copy = WorkspaceCopy(
            taskID: taskID,
            root: row["root"],
            rootDevice: UInt64(bitPattern: device),
            rootInode: UInt64(bitPattern: inode),
            baseline: try decode([String: String].self, row["baseline"], "baseline"),
            files: try decode([String: String].self, row["files"], "files"),
            revision: revision,
            warnings: try decode([String].self, row["warnings"], "warnings"),
            applied: Set(try decode([String].self, row["applied"], "applied"))
        )
        do { try copy.validate() } catch {
            throw TaskStoreError.corrupt("workspace copy: \(error.localizedDescription)")
        }
        return copy
    }

    private static func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ text: String, _ column: String) throws -> T {
        do { return try JSONDecoder().decode(type, from: Data(text.utf8)) } catch {
            throw TaskStoreError.corrupt("workspace copy \(column)")
        }
    }
}
