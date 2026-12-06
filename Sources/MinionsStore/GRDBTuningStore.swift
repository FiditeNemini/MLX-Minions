import Foundation
import GRDB
import MinionsCore
import MinionsEngine

/// Tuning proposals in SQLite (RT-005, D-048). Only a pending proposal can be decided, once.
public struct GRDBTuningStore: TuningStore {
    let database: MinionsDatabase

    public init(database: MinionsDatabase) { self.database = database }

    public func proposals() async throws -> [TuningProposal] {
        try await database.writer.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT record FROM tuning_proposals ORDER BY created_at DESC, rowid DESC"
            ).map(Self.decode)
        }
    }

    public func insert(_ proposal: TuningProposal) async throws {
        let json = try Self.encode(proposal)
        try await database.writer.write { db in
            try db.execute(
                sql: "INSERT INTO tuning_proposals (id, status, record, created_at) VALUES (?, ?, ?, ?)",
                arguments: [proposal.id.uuidString, proposal.status.rawValue, json, proposal.createdAt]
            )
        }
    }

    public func decide(id: UUID, status: TuningStatus) async throws -> TuningProposal {
        guard [.approved, .rejected, .outOfDate].contains(status) else {
            throw TunerError.invalid("A proposal is decided as approved, rejected or out of date.")
        }
        return try await database.writer.write { db in
            guard
                let text = try String.fetchOne(
                    db,
                    sql: "SELECT record FROM tuning_proposals WHERE id = ?",
                    arguments: [id.uuidString]
                )
            else { throw TunerError.notFound }
            var proposal = try Self.decode(text)
            guard proposal.status == .pending else { throw TunerError.notPending }
            proposal.status = status
            proposal.decidedAt = Date()
            try db.execute(
                sql: "UPDATE tuning_proposals SET status = ?, record = ? WHERE id = ?",
                arguments: [status.rawValue, try Self.encode(proposal), id.uuidString]
            )
            return proposal
        }
    }

    private static func encode(_ proposal: TuningProposal) throws -> String {
        String(decoding: try JSONEncoder().encode(proposal), as: UTF8.self)
    }

    private static func decode(_ text: String) throws -> TuningProposal {
        guard let proposal = try? JSONDecoder().decode(TuningProposal.self, from: Data(text.utf8)) else {
            throw TaskStoreError.corrupt("tuning_proposals")
        }
        return proposal
    }
}
