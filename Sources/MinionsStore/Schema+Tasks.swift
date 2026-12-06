import GRDB

/// Tables owned by the tasks area. Migration ids are prefixed "tasks-" and never reused.
/// Foreign keys stay inside this area: no table here references another area's tables.
enum TaskSchema {
    static func register(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("tasks-001-agents-tasks-steps-messages") { db in
            try db.create(table: "agents") { t in
                t.column("id", .text).primaryKey()
                t.column("name", .text).notNull()
                t.column("instructions", .text).notNull()
                t.column("allowed_capabilities", .text).notNull()
                t.column("skills", .text).notNull()
            }

            try db.create(table: "tasks") { t in
                t.column("id", .text).primaryKey()
                // Restrict: an agent with task history cannot be deleted from under it.
                t.column("agent_id", .text).notNull().references("agents", onDelete: .restrict)
                t.column("request", .text).notNull()
                t.column("state", .text).notNull()
                    .check(sql: "state IN ('queued','running','waiting','completed','failed','cancelled')")
                t.column("grants", .text).notNull()
                t.column("max_steps", .integer).notNull().check(sql: "max_steps > 0")
                t.column("max_tokens", .integer).notNull().check(sql: "max_tokens > 0")
                t.column("max_wall_clock_seconds", .integer).notNull()
                    .check(sql: "max_wall_clock_seconds > 0")
                t.column("steps_used", .integer).notNull().defaults(to: 0)
                t.column("tool_calls_used", .integer).notNull().defaults(to: 0)
                t.column("tokens_used", .integer).notNull().defaults(to: 0)
                t.column("wall_clock_used", .double).notNull().defaults(to: 0)
                t.column("parent_id", .text).references("tasks", onDelete: .setNull)
                t.column("created_at", .datetime).notNull()
                t.column("updated_at", .datetime).notNull()
                t.column("started_at", .datetime)
                t.column("finished_at", .datetime)
                t.column("failure_reason", .text)
                t.column("final_answer", .text)
            }
            try db.create(index: "tasks_by_state", on: "tasks", columns: ["state"])
            try db.create(index: "tasks_by_agent", on: "tasks", columns: ["agent_id"])

            try db.create(table: "task_steps") { t in
                t.column("id", .text).primaryKey()
                t.column("task_id", .text).notNull().references("tasks", onDelete: .cascade)
                t.column("sequence", .integer).notNull()
                t.column("kind", .text).notNull()
                t.column("content", .text).notNull()
                t.column("tool_name", .text)
                t.column("tool_call_id", .text)
                t.column("created_at", .datetime).notNull()
                t.uniqueKey(["task_id", "sequence"])
            }

            try db.create(table: "task_messages") { t in
                t.column("id", .text).primaryKey()
                t.column("task_id", .text).notNull().references("tasks", onDelete: .cascade)
                t.column("sequence", .integer).notNull()
                t.column("role", .text).notNull()
                t.column("content", .text).notNull()
                t.column("tool_call_id", .text)
                t.column("created_at", .datetime).notNull()
                t.uniqueKey(["task_id", "sequence"])
            }
        }

        // D-018 (agent profile copied at submit), the task's workspace folder, and structured
        // tool calls on assistant messages.
        migrator.registerMigration("tasks-002-workspace-agent-snapshot-tool-calls") { db in
            try db.alter(table: "tasks") { t in
                t.add(column: "workspace_path", .text)
                // JSON of the agent profile at submit. Null only on a row nothing could backfill.
                t.add(column: "agent_snapshot", .text)
            }
            try db.alter(table: "task_messages") { t in
                // JSON array of {id, name, argumentsJSON}; null when the message made no calls.
                t.add(column: "tool_calls", .text)
            }
            // Existing tasks take their agent as it is now: the best copy still available.
            try db.execute(
                sql: """
                    UPDATE tasks SET agent_snapshot = (
                        SELECT json_object(
                            'id', a.id, 'name', a.name, 'instructions', a.instructions,
                            'allowedCapabilities', json(a.allowed_capabilities), 'skills', json(a.skills))
                        FROM agents a WHERE a.id = tasks.agent_id)
                    """
            )
        }

        // RT-013: a follow-up is a new task linked to the finished task it continues. Deleting
        // that task keeps the continuation (with its own copy of the conversation), unlinked.
        migrator.registerMigration("tasks-003-continues-task") { db in
            try db.alter(table: "tasks") { t in
                t.add(column: "continues_task_id", .text).references("tasks", onDelete: .setNull)
            }
            try db.create(index: "tasks_by_continues", on: "tasks", columns: ["continues_task_id"])
        }

        // ST-002: a sandbox task's copy of its workspace (what was copied in, what the task left,
        // what the user applied). Task content, so it goes when the task is deleted.
        migrator.registerMigration("tasks-004-workspace-copies") { db in
            try db.create(table: "workspace_copies") { t in
                t.column("task_id", .text).primaryKey().references("tasks", onDelete: .cascade)
                t.column("root", .text).notNull()
                t.column("root_device", .integer).notNull()
                t.column("root_inode", .integer).notNull()
                t.column("revision", .text).notNull()
                // JSON objects of path -> text.
                t.column("baseline", .text).notNull()
                t.column("files", .text).notNull()
                // JSON arrays of strings.
                t.column("warnings", .text).notNull()
                t.column("applied", .text).notNull()
                t.column("updated_at", .double).notNull()
            }
        }

        // RT-007 (D-036): an agent's model, a task's type and the model and profile it ran on,
        // and model profiles (versions are never changed: a save adds one).
        migrator.registerMigration("tasks-005-models-and-profiles") { db in
            try db.alter(table: "agents") { t in
                t.add(column: "model", .text)
            }
            try db.alter(table: "tasks") { t in
                t.add(column: "task_type", .text).notNull().defaults(to: "general")
                    .check(sql: "task_type IN ('general','code','research','writing')")
                t.add(column: "model_id", .text)
                // JSON of the profile version recorded with the model; null: the app's defaults.
                t.add(column: "model_profile", .text)
            }
            try db.create(table: "model_profiles") { t in
                t.column("model", .text).notNull()
                t.column("task_type", .text).notNull()
                    .check(sql: "task_type IN ('general','code','research','writing')")
                t.column("version", .integer).notNull().check(sql: "version > 0")
                // JSON of the whole profile (settings, note, time).
                t.column("profile", .text).notNull()
                t.column("created_at", .datetime).notNull()
                t.primaryKey(["model", "task_type", "version"])
            }
            // Append-only, like the audit chain: a version is history.
            try db.execute(
                sql: """
                    CREATE TRIGGER model_profiles_no_update BEFORE UPDATE ON model_profiles
                    BEGIN SELECT RAISE(ABORT, 'model profile versions are never changed'); END;
                    CREATE TRIGGER model_profiles_no_delete BEFORE DELETE ON model_profiles
                    BEGIN SELECT RAISE(ABORT, 'model profile versions are never deleted'); END;
                    """
            )
        }
        // self-improve (D-043): each agent's answer key, and the history of its instructions.
        migrator.registerMigration("tasks-006-answer-keys-and-agent-versions") { db in
            try db.create(table: "answer_keys") { t in
                t.column("agent_id", .text).primaryKey().references("agents", onDelete: .cascade)
                // JSON array of AnswerKeyCase.
                t.column("cases", .text).notNull()
                t.column("updated_at", .datetime).notNull()
            }
            try db.create(table: "agent_versions") { t in
                t.column("agent_id", .text).notNull().references("agents", onDelete: .cascade)
                t.column("version", .integer).notNull().check(sql: "version > 0")
                // JSON of the whole AgentVersion.
                t.column("record", .text).notNull()
                t.primaryKey(["agent_id", "version"])
            }
            try db.execute(
                sql: """
                    CREATE TRIGGER agent_versions_no_update BEFORE UPDATE ON agent_versions
                    BEGIN SELECT RAISE(ABORT, 'agent versions are never changed'); END;
                    """
            )
        }
        // toolsets (D-043): proposed, built and published toolsets.
        migrator.registerMigration("tasks-007-toolsets") { db in
            try db.create(table: "toolsets") { t in
                t.column("id", .text).primaryKey()
                t.column("name", .text).notNull()
                t.column("state", .text).notNull()
                // JSON of the whole ToolsetRecord (files bounded at 2 MiB).
                t.column("record", .text).notNull()
                t.column("created_at", .datetime).notNull()
            }
            try db.create(index: "toolsets_by_name", on: "toolsets", columns: ["name", "state"])
        }
        // toolsets (D-043): the published toolset an agent's sandbox tasks run with.
        migrator.registerMigration("tasks-008-agent-toolset") { db in
            try db.alter(table: "agents") { t in t.add(column: "toolset", .text) }
        }
        // p8-templates (RT-019).
        // p8-schedules (RT-020).
        migrator.registerMigration("tasks-010-schedules") { db in
            try db.create(table: "schedules") { t in
                t.column("id", .text).primaryKey()
                // JSON of the whole Schedule.
                t.column("record", .text).notNull()
            }
        }
        migrator.registerMigration("tasks-009-templates") { db in
            try db.create(table: "templates") { t in
                t.column("id", .text).primaryKey()
                t.column("name", .text).notNull()
                // JSON of the whole TaskTemplate.
                t.column("record", .text).notNull()
            }
        }
        // p8-skills (RT-018, D-047): the current version of each skill, and every version.
        migrator.registerMigration("tasks-011-skills") { db in
            try db.create(table: "skill_versions") { t in
                t.column("name", .text).notNull()
                t.column("version", .integer).notNull().check(sql: "version > 0")
                // JSON of the whole Skill (resources bounded at 256 KiB).
                t.column("record", .text).notNull()
                t.primaryKey(["name", "version"])
            }
            try db.execute(
                sql: """
                    CREATE TRIGGER skill_versions_no_update BEFORE UPDATE ON skill_versions
                    BEGIN SELECT RAISE(ABORT, 'skill versions are never changed'); END;
                    CREATE TRIGGER skill_versions_no_delete BEFORE DELETE ON skill_versions
                    BEGIN SELECT RAISE(ABORT, 'skill versions are never deleted'); END;
                    """
            )
            try db.create(table: "skills") { t in
                t.column("name", .text).primaryKey()
                t.column("version", .integer).notNull()
            }
        }
        // p8-tuner (RT-005, D-048): tuning proposals with their benchmark evidence.
        // p9-import (OP-010, D-051): finished Minions tasks, read-only.
        migrator.registerMigration("tasks-013-imported-history") { db in
            try db.create(table: "imported_tasks") { t in
                t.column("id", .text).primaryKey()
                t.column("created_at", .datetime).notNull()
                // JSON of the whole ImportedTask (texts bounded at 256 KiB each).
                t.column("record", .text).notNull()
            }
        }
        // p7-observer (OB-003, D-052): recordings shared with viewers (definitions only).
        migrator.registerMigration("tasks-014-observer-recordings") { db in
            try db.create(table: "observer_recordings") { t in
                t.column("id", .text).primaryKey()
                // JSON of the whole ObserverRecording.
                t.column("record", .text).notNull()
            }
        }
        migrator.registerMigration("tasks-012-tuning") { db in
            try db.create(table: "tuning_proposals") { t in
                t.column("id", .text).primaryKey()
                t.column("status", .text).notNull()
                // JSON of the whole TuningProposal.
                t.column("record", .text).notNull()
                t.column("created_at", .datetime).notNull()
            }
        }
        // UAT 26 Nov: a task's project, a label the user files it under (null: none).
        // rt-006 (D-076): images on user messages (JSON array of ChatImage; null: none).
        migrator.registerMigration("tasks-016-message-images") { db in
            try db.alter(table: "task_messages") { t in t.add(column: "images", .text) }
        }
        migrator.registerMigration("tasks-015-task-project") { db in
            try db.alter(table: "tasks") { t in t.add(column: "project", .text) }
            try db.create(index: "tasks_by_project", on: "tasks", columns: ["project"])
        }
        // agent-teams (D-078): the team an agent is grouped under (null: none). Grants nothing.
        migrator.registerMigration("tasks-017-agent-team") { db in
            try db.alter(table: "agents") { t in t.add(column: "team", .text) }
        }
        // UAT 28 Nov (D-080): a team's colour and place in the Agents list. Names compare
        // case-insensitively, like the grouping; position null: after the placed teams.
        migrator.registerMigration("tasks-018-team-styles") { db in
            try db.create(table: "agent_teams") { t in
                t.column("name", .text).notNull().primaryKey().collate(.nocase)
                t.column("colour", .text)
                t.column("position", .integer)
            }
        }
        // D-081: the most context an agent's tasks use (null: the model's limit).
        migrator.registerMigration("tasks-019-agent-context-limit") { db in
            try db.alter(table: "agents") { t in t.add(column: "context_limit", .integer) }
        }
        // D-129: tools switched off for an agent (a JSON list of names; null: none).
        migrator.registerMigration("tasks-020-agent-disabled-tools") { db in
            try db.alter(table: "agents") { t in t.add(column: "disabled_tools", .text) }
        }
    }
}
