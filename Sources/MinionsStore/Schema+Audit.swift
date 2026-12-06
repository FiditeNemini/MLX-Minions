import GRDB

/// Tables owned by the audit area. Migration ids are prefixed "audit-" and never reused.
///
/// The audit log must outlive what it describes, so no column references another area's table:
/// `task_id` and the agent id are plain text copies. The table is append-only: triggers reject
/// UPDATE and DELETE as defence in depth (the hash chain is what proves integrity, since a
/// database file can always be edited around its triggers).
enum AuditSchema {
    static func register(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("audit-001-entries") { db in
            try db.execute(
                sql: """
                    CREATE TABLE audit_entries (
                        seq INTEGER PRIMARY KEY NOT NULL,
                        at_ms INTEGER NOT NULL,
                        actor_kind TEXT NOT NULL,
                        actor_agent_id TEXT,
                        actor_agent_name TEXT,
                        task_id TEXT,
                        parent_seq INTEGER,
                        action TEXT NOT NULL,
                        outcome TEXT NOT NULL,
                        detail TEXT NOT NULL,
                        prev_hash TEXT NOT NULL,
                        hash TEXT NOT NULL
                    ) STRICT;
                    CREATE INDEX audit_entries_task ON audit_entries(task_id, seq);
                    CREATE INDEX audit_entries_action ON audit_entries(action, seq);
                    CREATE INDEX audit_entries_agent ON audit_entries(actor_agent_id, seq);
                    CREATE TRIGGER audit_entries_no_update BEFORE UPDATE ON audit_entries
                    BEGIN SELECT RAISE(ABORT, 'audit entries are append-only'); END;
                    CREATE TRIGGER audit_entries_no_delete BEFORE DELETE ON audit_entries
                    BEGIN SELECT RAISE(ABORT, 'audit entries are append-only'); END;
                    """
            )
        }
    }
}
