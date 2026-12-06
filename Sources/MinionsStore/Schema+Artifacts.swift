import GRDB

/// Tables owned by the artifacts area. Migration ids are prefixed "artifacts-" and never reused.
/// Task and agent ids are plain TEXT: those tables belong to other areas, so no foreign keys.
enum ArtifactSchema {
    static func register(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("artifacts-001-tables") { db in
            try db.execute(
                sql: """
                    CREATE TABLE artifacts (
                        id TEXT PRIMARY KEY NOT NULL,
                        sha256 TEXT NOT NULL CHECK (length(sha256) = 64),
                        size INTEGER NOT NULL CHECK (size >= 0),
                        name TEXT NOT NULL,
                        media_type TEXT NOT NULL,
                        task_id TEXT NOT NULL,
                        agent_id TEXT NOT NULL,
                        created_at REAL NOT NULL
                    );
                    CREATE INDEX artifacts_by_task ON artifacts (task_id, created_at);
                    CREATE INDEX artifacts_by_sha ON artifacts (sha256);
                    CREATE TABLE artifact_grants (
                        artifact_id TEXT NOT NULL REFERENCES artifacts (id) ON DELETE CASCADE,
                        task_id TEXT NOT NULL,
                        PRIMARY KEY (artifact_id, task_id)
                    ) WITHOUT ROWID;
                    """
            )
        }
    }
}
