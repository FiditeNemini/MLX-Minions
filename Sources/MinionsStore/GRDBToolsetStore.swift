import Foundation
import GRDB
import MinionsCore
import MinionsEngine

/// Toolsets in SQLite (D-043). Each change reads, checks the transition and writes in one
/// transaction, so two windows can't both build or publish one proposal.
public struct GRDBToolsetStore: ToolsetStore {
    let database: MinionsDatabase
    let now: @Sendable () -> Date

    public init(database: MinionsDatabase, now: @escaping @Sendable () -> Date = { Date() }) {
        self.database = database
        self.now = now
    }

    public func propose(_ draft: ToolsetDraft) async throws -> ToolsetRecord {
        guard draft.files.count <= ToolsetRecord.maxFiles,
            draft.files.values.reduce(0, { $0 + $1.utf8.count }) <= ToolsetRecord.maxTotalBytes,
            draft.files.keys.allSatisfy(WorkspaceCopy.isAllowed),
            draft.files["toolset.json"] != nil
        else { throw ToolsetError.invalid("The toolset's files are over the limits or misnamed.") }
        let stamp = now()
        let record = ToolsetRecord(
            id: UUID(),
            name: draft.manifest.name,
            version: draft.manifest.version,
            files: draft.files,
            note: draft.note,
            taskID: draft.taskID,
            agentID: draft.agentID,
            state: .proposed,
            createdAt: stamp,
            updatedAt: stamp
        )
        try await database.writer.write { db in try Self.insert(record, db) }
        return record
    }

    public func all() async throws -> [ToolsetRecord] {
        try await database.writer.read { db in
            try String.fetchAll(db, sql: "SELECT record FROM toolsets ORDER BY created_at DESC, rowid DESC")
                .map(Self.decode)
        }
    }

    public func record(id: UUID) async throws -> ToolsetRecord? {
        try await database.writer.read { db in try Self.fetch(id, db) }
    }

    @discardableResult
    public func markBuilding(id: UUID) async throws -> ToolsetRecord {
        try await change(id, to: .building) { $0.log = nil }
    }

    @discardableResult
    public func markBuilt(id: UUID, image: String, digest: String, scan: ToolsetScan) async throws
        -> ToolsetRecord
    {
        try await change(id, to: .built) {
            $0.image = image
            $0.digest = digest
            $0.scan = scan
        }
    }

    @discardableResult
    public func markFailed(id: UUID, log: String) async throws -> ToolsetRecord {
        try await change(id, to: .failed) { $0.log = String(log.suffix(ToolsetRecord.maxLogBytes)) }
    }

    @discardableResult
    public func markPublished(id: UUID) async throws -> ToolsetRecord {
        let stamp = now()
        return try await database.writer.write { db in
            guard var record = try Self.fetch(id, db) else { throw ToolsetError.notFound }
            try ToolsetTransitions.check(record.state, to: .published)
            for text in try String.fetchAll(
                db,
                sql: "SELECT record FROM toolsets WHERE name = ? AND state = 'published'",
                arguments: [record.name]
            ) {
                var old = try Self.decode(text)
                old.state = .superseded
                old.updatedAt = stamp
                try Self.update(old, db)
            }
            record.state = .published
            record.updatedAt = stamp
            try Self.update(record, db)
            return record
        }
    }

    @discardableResult
    public func reject(id: UUID) async throws -> ToolsetRecord {
        try await change(id, to: .rejected) { _ in }
    }

    public func published(name: String) async throws -> ToolsetRecord? {
        try await database.writer.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT record FROM toolsets WHERE name = ? AND state = 'published'",
                arguments: [name]
            ).map(Self.decode)
        }
    }

    // MARK: Rows

    private func change(
        _ id: UUID,
        to state: ToolsetState,
        _ edit: @escaping @Sendable (inout ToolsetRecord) -> Void
    ) async throws -> ToolsetRecord {
        let stamp = now()
        return try await database.writer.write { db in
            guard var record = try Self.fetch(id, db) else { throw ToolsetError.notFound }
            try ToolsetTransitions.check(record.state, to: state)
            record.state = state
            record.updatedAt = stamp
            edit(&record)
            try Self.update(record, db)
            return record
        }
    }

    private static func fetch(_ id: UUID, _ db: Database) throws -> ToolsetRecord? {
        try String.fetchOne(db, sql: "SELECT record FROM toolsets WHERE id = ?", arguments: [id.uuidString])
            .map(decode)
    }

    private static func decode(_ text: String) throws -> ToolsetRecord {
        guard let record = try? JSONDecoder().decode(ToolsetRecord.self, from: Data(text.utf8)) else {
            throw TaskStoreError.corrupt("toolsets")
        }
        return record
    }

    private static func json(_ record: ToolsetRecord) throws -> String {
        String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
    }

    private static func insert(_ record: ToolsetRecord, _ db: Database) throws {
        try db.execute(
            sql: "INSERT INTO toolsets (id, name, state, record, created_at) VALUES (?, ?, ?, ?, ?)",
            arguments: [
                record.id.uuidString, record.name, record.state.rawValue, try json(record), record.createdAt,
            ]
        )
    }

    private static func update(_ record: ToolsetRecord, _ db: Database) throws {
        try db.execute(
            sql: "UPDATE toolsets SET state = ?, record = ? WHERE id = ?",
            arguments: [record.state.rawValue, try json(record), record.id.uuidString]
        )
    }
}
