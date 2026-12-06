import GRDB

/// Tables owned by the outbox area. Migration ids are prefixed "outbox-" and never reused.
enum OutboxSchema {
    static func register(in migrator: inout DatabaseMigrator) {
        // One row per content-free status event. `sequence` is AUTOINCREMENT so it is strictly
        // increasing, never reused after pruning, and rolls back with an aborted transaction
        // (so it is gapless). Only ids, enumerated states, counts and a timestamp are stored.
        // task_id / agent_id carry no foreign key: those tables belong to another area.
        migrator.registerMigration("outbox-001-status-events") { db in
            try db.execute(
                sql: """
                    CREATE TABLE status_events (
                        sequence INTEGER PRIMARY KEY AUTOINCREMENT,
                        task_id TEXT NOT NULL,
                        agent_id TEXT NOT NULL,
                        parent_id TEXT,
                        event TEXT NOT NULL,
                        state TEXT NOT NULL,
                        reason TEXT,
                        tool_calls INTEGER NOT NULL DEFAULT 0 CHECK (tool_calls >= 0),
                        tokens INTEGER NOT NULL DEFAULT 0 CHECK (tokens >= 0),
                        timestamp REAL NOT NULL
                    )
                    """
            )
            try db.execute(sql: "CREATE INDEX status_events_task ON status_events (task_id, sequence)")
        }
    }
}
