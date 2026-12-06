import GRDB

/// Tables owned by the messages area (RT-015). Ids of agents, tasks and artifacts are plain text:
/// no table here references another area's tables.
enum MessageSchema {
    static func register(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("messages-001-tables") { db in
            try db.execute(
                sql: """
                    CREATE TABLE agent_messages (
                        id TEXT PRIMARY KEY NOT NULL,
                        sender_agent_id TEXT NOT NULL,
                        sender_task_id TEXT NOT NULL,
                        recipient_agent_id TEXT NOT NULL,
                        body TEXT NOT NULL CHECK (length(body) > 0),
                        created_at REAL NOT NULL
                    );
                    CREATE INDEX agent_messages_by_recipient ON agent_messages (recipient_agent_id, created_at);
                    CREATE INDEX agent_messages_by_task ON agent_messages (sender_task_id);
                    CREATE TABLE message_artifacts (
                        message_id TEXT NOT NULL REFERENCES agent_messages (id) ON DELETE CASCADE,
                        artifact_id TEXT NOT NULL,
                        position INTEGER NOT NULL,
                        PRIMARY KEY (message_id, artifact_id)
                    ) WITHOUT ROWID;
                    CREATE INDEX message_artifacts_by_artifact ON message_artifacts (artifact_id);
                    """
            )
        }
    }
}
