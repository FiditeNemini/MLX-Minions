import GRDB

/// SE-001 (D-082): the improvement memory. Migration ids are prefixed "improvement-" and never
/// reused. Scope rows carry no foreign key: an agent's memory outlives the agent.
enum ImprovementMemorySchema {
    static func register(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("improvement-001-memory") { db in
            try db.execute(
                sql: """
                    CREATE TABLE improvement_hypotheses (
                        id TEXT PRIMARY KEY,
                        scope_kind TEXT NOT NULL,
                        scope_key TEXT NOT NULL,
                        cause_key TEXT NOT NULL,
                        root_cause TEXT NOT NULL,
                        status TEXT NOT NULL,
                        created_at REAL NOT NULL,
                        updated_at REAL NOT NULL,
                        UNIQUE (scope_kind, scope_key, cause_key)
                    )
                    """
            )
            try db.execute(
                sql: """
                    CREATE TABLE improvement_attempts (
                        id TEXT PRIMARY KEY,
                        hypothesis_id TEXT NOT NULL REFERENCES improvement_hypotheses(id) ON DELETE CASCADE,
                        target TEXT NOT NULL,
                        change TEXT NOT NULL,
                        prediction TEXT NOT NULL,
                        observed TEXT NOT NULL,
                        decision TEXT NOT NULL,
                        provenance TEXT NOT NULL,
                        created_at REAL NOT NULL,
                        decided_at REAL
                    )
                    """
            )
            try db.execute(
                sql:
                    "CREATE INDEX improvement_attempts_by_hypothesis ON improvement_attempts (hypothesis_id, created_at)"
            )
            try db.execute(
                sql:
                    "CREATE INDEX improvement_hypotheses_by_scope ON improvement_hypotheses (scope_kind, scope_key, updated_at)"
            )
        }
        // SE-006 (D-089): the Improver's proposal cards. No foreign key to agents (the memory
        // outlives an agent); the record is JSON like the other improvement rows.
        migrator.registerMigration("improvement-003-proposals") { db in
            try db.execute(
                sql: """
                    CREATE TABLE improver_proposals (
                        id TEXT PRIMARY KEY,
                        agent_id TEXT NOT NULL,
                        status TEXT NOT NULL,
                        record TEXT NOT NULL,
                        created_at REAL NOT NULL
                    )
                    """
            )
            try db.execute(
                sql: "CREATE INDEX improver_proposals_by_agent ON improver_proposals (agent_id, created_at)"
            )
        }
        // D-099: Feedback the user shared with the Improver. D-100: lessons condensed from a
        // scope's memory, kept or discarded by the user. JSON records, like the other rows.
        migrator.registerMigration("improvement-004-notes-lessons") { db in
            try db.execute(
                sql: """
                    CREATE TABLE improver_feedback (
                        id TEXT PRIMARY KEY,
                        record TEXT NOT NULL,
                        created_at REAL NOT NULL
                    )
                    """
            )
            try db.execute(
                sql: """
                    CREATE TABLE improvement_lessons (
                        id TEXT PRIMARY KEY,
                        scope_kind TEXT NOT NULL,
                        scope_key TEXT NOT NULL,
                        status TEXT NOT NULL,
                        record TEXT NOT NULL,
                        created_at REAL NOT NULL
                    )
                    """
            )
            try db.execute(
                sql:
                    "CREATE INDEX improvement_lessons_by_scope ON improvement_lessons (scope_kind, scope_key, created_at)"
            )
        }
        // SE-004 (D-102): the user's verdict on a task as a training example. No foreign key:
        // a verdict on a deleted task is simply never used.
        migrator.registerMigration("improvement-005-trace-verdicts") { db in
            try db.execute(
                sql: """
                    CREATE TABLE trace_verdicts (
                        task_id TEXT PRIMARY KEY,
                        verdict TEXT NOT NULL,
                        decided_at REAL NOT NULL
                    )
                    """
            )
        }
        // SE-002 (D-087): content-free evidence mined from real tasks. No foreign key to tasks:
        // evidence outlives a deleted task, as the memory outlives an agent.
        migrator.registerMigration("improvement-002-evidence") { db in
            try db.execute(
                sql: """
                    CREATE TABLE improvement_evidence (
                        id TEXT PRIMARY KEY,
                        scope_kind TEXT NOT NULL,
                        scope_key TEXT NOT NULL,
                        kind TEXT NOT NULL,
                        task_id TEXT NOT NULL,
                        count INTEGER NOT NULL CHECK (count > 0),
                        observed_at REAL NOT NULL,
                        hypothesis_id TEXT REFERENCES improvement_hypotheses(id) ON DELETE SET NULL,
                        UNIQUE (scope_kind, scope_key, kind, task_id)
                    )
                    """
            )
            try db.execute(
                sql:
                    "CREATE INDEX improvement_evidence_by_scope ON improvement_evidence (scope_kind, scope_key, observed_at)"
            )
        }
    }
}
