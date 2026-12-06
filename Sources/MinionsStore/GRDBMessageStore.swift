import Foundation
import GRDB
import MinionsCore
import MinionsEngine

/// RT-015: agent messages on the app database. A send validates and inserts in one transaction, so
/// the per-task and total limits cannot be passed by two sends racing each other.
public struct GRDBMessageStore: MessageStore {
    private let database: MinionsDatabase
    private let now: @Sendable () -> Date

    public init(database: MinionsDatabase, now: @escaping @Sendable () -> Date = { Date() }) {
        self.database = database
        self.now = now
    }

    public func send(_ new: NewAgentMessage) async throws -> AgentMessage {
        guard !new.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MessageError.empty
        }
        guard new.text.utf8.count <= MessageRules.maxBytes else {
            throw MessageError.tooLong(limit: MessageRules.maxBytes)
        }
        guard new.artifactIDs.count <= MessageRules.maxAttachments else {
            throw MessageError.tooManyAttachments(limit: MessageRules.maxAttachments)
        }
        guard Set(new.artifactIDs).count == new.artifactIDs.count else {
            throw MessageError.duplicateAttachment
        }
        guard new.senderAgentID != new.recipientAgentID else { throw MessageError.toSelf }
        let message = AgentMessage(
            id: UUID(),
            senderAgentID: new.senderAgentID,
            senderTaskID: new.senderTaskID,
            recipientAgentID: new.recipientAgentID,
            text: new.text,
            artifactIDs: new.artifactIDs,
            createdAt: now()
        )
        return try await database.writer.write { db in
            // The sender is the agent of a task that is running now; a finished task cannot send.
            let sender = try String.fetchOne(
                db,
                sql: "SELECT agent_id FROM tasks WHERE id = ? AND state = 'running'",
                arguments: [new.senderTaskID.uuidString]
            )
            guard sender == new.senderAgentID.uuidString else { throw MessageError.unknownSender }
            let recipient =
                try Int.fetchOne(
                    db,
                    sql: "SELECT 1 FROM agents WHERE id = ?",
                    arguments: [new.recipientAgentID.uuidString]
                ) != nil
            guard recipient else { throw MessageError.unknownRecipient(new.recipientAgentID) }
            let byTask =
                try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM agent_messages WHERE sender_task_id = ?",
                    arguments: [new.senderTaskID.uuidString]
                ) ?? 0
            guard byTask < MessageRules.maxPerTask else {
                throw MessageError.taskLimitReached(limit: MessageRules.maxPerTask)
            }
            let total = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM agent_messages") ?? 0
            guard total < MessageRules.maxRetained else {
                throw MessageError.storeFull(limit: MessageRules.maxRetained)
            }
            try db.execute(
                sql: """
                    INSERT INTO agent_messages (id, sender_agent_id, sender_task_id, recipient_agent_id,
                        body, created_at)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    message.id.uuidString, message.senderAgentID.uuidString,
                    message.senderTaskID.uuidString, message.recipientAgentID.uuidString, message.text,
                    message.createdAt.timeIntervalSince1970,
                ]
            )
            for (position, artifact) in message.artifactIDs.enumerated() {
                try db.execute(
                    sql: "INSERT INTO message_artifacts (message_id, artifact_id, position) VALUES (?, ?, ?)",
                    arguments: [message.id.uuidString, artifact.uuidString, position]
                )
            }
            return message
        }
    }

    public func inbox(agentID: UUID, limit: Int) async throws -> [AgentMessage] {
        let limit = min(max(limit, 1), 100)
        return try await database.writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT * FROM agent_messages WHERE recipient_agent_id = ?
                    ORDER BY created_at DESC, rowid DESC LIMIT ?
                    """,
                arguments: [agentID.uuidString, limit]
            ).map { try Self.message(from: $0, in: db) }
        }
    }

    public func isShared(artifactID: UUID, withAgent agentID: UUID) async throws -> Bool {
        try await database.writer.read { db in
            try Bool.fetchOne(
                db,
                sql: """
                    SELECT EXISTS (
                        SELECT 1 FROM message_artifacts ma JOIN agent_messages m ON m.id = ma.message_id
                        WHERE ma.artifact_id = ? AND m.recipient_agent_id = ?)
                    """,
                arguments: [artifactID.uuidString, agentID.uuidString]
            ) ?? false
        }
    }

    public func sent(byTask taskID: UUID) async throws -> [AgentMessage] {
        try await database.writer.read { db in
            try Row.fetchAll(
                db,
                sql: "SELECT * FROM agent_messages WHERE sender_task_id = ? ORDER BY created_at, rowid",
                arguments: [taskID.uuidString]
            ).map { try Self.message(from: $0, in: db) }
        }
    }

    public func recent(limit: Int) async throws -> [AgentMessage] {
        let limit = min(max(limit, 1), 1000)
        return try await database.writer.read { db in
            try Row.fetchAll(
                db,
                sql: "SELECT * FROM agent_messages ORDER BY created_at DESC, rowid DESC LIMIT ?",
                arguments: [limit]
            ).map { try Self.message(from: $0, in: db) }
        }
    }

    private static func message(from row: Row, in db: Database) throws -> AgentMessage {
        func uuid(_ column: String) throws -> UUID {
            guard let text: String = row[column], let id = UUID(uuidString: text) else {
                throw TaskStoreError.corrupt(column)
            }
            return id
        }
        let id = try uuid("id")
        let seconds: Double = row["created_at"]
        let attachments = try String.fetchAll(
            db,
            sql: "SELECT artifact_id FROM message_artifacts WHERE message_id = ? ORDER BY position",
            arguments: [id.uuidString]
        ).compactMap { UUID(uuidString: $0) }
        return AgentMessage(
            id: id,
            senderAgentID: try uuid("sender_agent_id"),
            senderTaskID: try uuid("sender_task_id"),
            recipientAgentID: try uuid("recipient_agent_id"),
            text: row["body"],
            artifactIDs: attachments,
            createdAt: Date(timeIntervalSince1970: seconds)
        )
    }
}
