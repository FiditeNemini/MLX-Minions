import Foundation
import GRDB
import MinionsCore
import MinionsEngine

/// RT-011: agents, tasks, steps and messages on the app database.
///
/// Protocol methods each run in their own transaction. The `static` functions taking a GRDB
/// `Database` are for callers composing several writes (a transition, its status event and its
/// audit entry) in one transaction.
public struct GRDBTaskStore: AgentStore, TaskStore {
    private let database: MinionsDatabase
    private let now: @Sendable () -> Date

    public init(database: MinionsDatabase, now: @escaping @Sendable () -> Date = { Date() }) {
        self.database = database
        self.now = now
    }

    // MARK: Agents

    public func agents() async throws -> [AgentProfile] {
        try await database.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM agents ORDER BY rowid").map(Self.agent(from:))
        }
    }

    // MARK: Team styles (D-080)

    public func teamStyles() async throws -> [TeamStyle] {
        try await database.writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT name, colour, position FROM agent_teams
                    ORDER BY position IS NULL, position, name COLLATE NOCASE
                    """
            )
            .enumerated().map { index, row in
                TeamStyle(
                    name: row["name"],
                    colour: (row["colour"] as String?).flatMap(TeamColour.init(rawValue:)),
                    position: (row["position"] as Int?) ?? Int.max / 2 + index
                )
            }
        }
    }

    public func setTeamColour(_ colour: TeamColour?, for team: String) async throws {
        let name = try Self.teamName(team)
        try await database.writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO agent_teams (name, colour) VALUES (?, ?)
                    ON CONFLICT(name) DO UPDATE SET colour = excluded.colour
                    """,
                arguments: [name, colour?.rawValue]
            )
            try Self.dropEmptyTeamStyles(db)
        }
    }

    public func setTeamOrder(_ teams: [String]) async throws {
        let names = try teams.map(Self.teamName)
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE agent_teams SET position = NULL")
            for (position, name) in names.enumerated() {
                try db.execute(
                    sql: """
                        INSERT INTO agent_teams (name, position) VALUES (?, ?)
                        ON CONFLICT(name) DO UPDATE SET position = excluded.position
                        """,
                    arguments: [name, position]
                )
            }
            try Self.dropEmptyTeamStyles(db)
        }
    }

    public func renameTeamStyle(_ team: String, to newName: String) async throws {
        let old = try Self.teamName(team)
        let new: String?
        do { new = try AgentTeam.normalize(newName) } catch {
            throw TaskStoreError.invalid(error.localizedDescription)
        }
        try await database.writer.write { db in
            guard let new, new.caseInsensitiveCompare(old) != .orderedSame else {
                if new == nil {
                    try db.execute(sql: "DELETE FROM agent_teams WHERE name = ?", arguments: [old])
                } else {
                    try db.execute(
                        sql: "UPDATE agent_teams SET name = ? WHERE name = ?",
                        arguments: [new, old]
                    )
                }
                return
            }
            let taken =
                try Bool.fetchOne(db, sql: "SELECT 1 FROM agent_teams WHERE name = ?", arguments: [new])
                ?? false
            if taken {
                try db.execute(sql: "DELETE FROM agent_teams WHERE name = ?", arguments: [old])
            } else {
                try db.execute(sql: "UPDATE agent_teams SET name = ? WHERE name = ?", arguments: [new, old])
            }
        }
    }

    private static func teamName(_ team: String) throws -> String {
        let name: String?
        do { name = try AgentTeam.normalize(team) } catch {
            throw TaskStoreError.invalid(error.localizedDescription)
        }
        guard let name else { throw TaskStoreError.invalid("A team needs a name.") }
        return name
    }

    private static func dropEmptyTeamStyles(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM agent_teams WHERE colour IS NULL AND position IS NULL")
    }

    public func agent(id: UUID) async throws -> AgentProfile? {
        try await database.writer.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM agents WHERE id = ?", arguments: [id.uuidString])
                .map(Self.agent(from:))
        }
    }

    public func saveAgent(_ agent: AgentProfile) async throws {
        let name = agent.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw TaskStoreError.invalid("An agent needs a name.") }
        try Self.check(name, limit: TaskLimits.maxNameBytes, field: "Agent name")
        try Self.check(agent.instructions, limit: TaskLimits.maxInstructionsBytes, field: "Instructions")
        let capabilities = try Self.encode(agent.allowedCapabilities)
        // p8-skills (RT-018): names only, checked again (and resolved) when a task runs.
        guard agent.skills.count <= Skill.maxPerAgent, Set(agent.skills).count == agent.skills.count,
            agent.skills.allSatisfy(Skill.isValidName)
        else {
            throw TaskStoreError.invalid(
                "An agent holds at most \(Skill.maxPerAgent) different skills, each named in lower-case letters, digits and dashes."
            )
        }
        let skills = try Self.encode(agent.skills)
        if let model = agent.model {
            do { try ModelID.validate(model) } catch {
                throw TaskStoreError.invalid(error.localizedDescription)
            }
        }
        if let toolset = agent.toolset, !ToolsetManifest.isValidName(toolset) {
            throw TaskStoreError.invalid("A toolset name is lower-case letters, digits and dashes.")
        }
        let team: String?
        do { team = try AgentTeam.normalize(agent.team) } catch {
            throw TaskStoreError.invalid(error.localizedDescription)
        }
        let contextLimit: Int?
        do { contextLimit = try AgentContextLimit.normalize(agent.contextLimit) } catch {
            throw TaskStoreError.invalid(error.localizedDescription)
        }
        do { try AgentToolNames.validate(agent.disabledTools) } catch {
            throw TaskStoreError.invalid(error.localizedDescription)
        }
        let disabled = try Self.encode(agent.disabledTools.sorted())
        try await database.writer.write { db in
            // An upsert (not INSERT OR REPLACE) keeps the row, so tasks referencing it survive.
            try db.execute(
                sql: """
                    INSERT INTO agents (id, name, instructions, allowed_capabilities, skills, model, toolset, team,
                        context_limit, disabled_tools)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET name = excluded.name,
                        instructions = excluded.instructions,
                        allowed_capabilities = excluded.allowed_capabilities,
                        skills = excluded.skills, model = excluded.model, toolset = excluded.toolset,
                        team = excluded.team, context_limit = excluded.context_limit,
                        disabled_tools = excluded.disabled_tools
                    """,
                arguments: [
                    agent.id.uuidString, name, agent.instructions, capabilities, skills, agent.model,
                    agent.toolset, team, contextLimit, disabled,
                ]
            )
        }
    }

    public func deleteAgent(id: UUID) async throws {
        try await database.writer.write { db in
            let referenced =
                try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM tasks WHERE agent_id = ?",
                    arguments: [id.uuidString]
                ) ?? 0
            if referenced > 0 { throw TaskStoreError.agentHasTasks(id) }
            try db.execute(sql: "DELETE FROM agents WHERE id = ?", arguments: [id.uuidString])
            if db.changesCount == 0 { throw TaskStoreError.agentNotFound(id) }
        }
    }

    // MARK: Tasks

    public func createTask(_ new: NewTask) async throws -> TaskRecord {
        let stamp = now()
        return try await database.writer.write { db in try Self.createTask(db, new, at: stamp) }
    }

    public func task(id: UUID) async throws -> TaskRecord? {
        try await database.writer.read { db in try Self.fetchTask(db, id: id) }
    }

    public func detail(id: UUID) async throws -> TaskDetail? {
        try await database.writer.read { db in
            guard let task = try Self.fetchTask(db, id: id) else { return nil }
            let steps = try Row.fetchAll(
                db,
                sql: "SELECT * FROM task_steps WHERE task_id = ? ORDER BY sequence",
                arguments: [id.uuidString]
            ).map(Self.step(from:))
            let messages = try Row.fetchAll(
                db,
                sql: "SELECT * FROM task_messages WHERE task_id = ? ORDER BY sequence",
                arguments: [id.uuidString]
            ).map(Self.message(from:))
            return TaskDetail(task: task, steps: steps, messages: messages)
        }
    }

    public func tasks(state: TaskState?, agentID: UUID?) async throws -> [TaskRecord] {
        try await database.writer.read { db in
            var clauses: [String] = []
            var arguments: [any DatabaseValueConvertible] = []
            if let state {
                clauses.append("state = ?")
                arguments.append(state.rawValue)
            }
            if let agentID {
                clauses.append("agent_id = ?")
                arguments.append(agentID.uuidString)
            }
            // Only fixed fragments are concatenated; every value is a bound argument.
            let filter = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")
            return try Row.fetchAll(
                db,
                sql: "SELECT * FROM tasks\(filter) ORDER BY created_at DESC, rowid DESC",
                arguments: StatementArguments(arguments)
            ).map(Self.task(from:))
        }
    }

    public func children(of parentID: UUID) async throws -> [TaskRecord] {
        try await database.writer.read { db in
            try Row.fetchAll(
                db,
                sql: "SELECT * FROM tasks WHERE parent_id = ? ORDER BY created_at, rowid",
                arguments: [parentID.uuidString]
            ).map(Self.task(from:))
        }
    }

    public func nextQueued() async throws -> TaskRecord? {
        try await database.writer.read { db in try Self.nextQueued(db) }
    }

    public func transition(
        taskID: UUID,
        to state: TaskState,
        failureReason: String?,
        finalAnswer: String?
    ) async throws -> TaskRecord {
        let stamp = now()
        return try await database.writer.write { db in
            try Self.transition(
                db,
                taskID: taskID,
                to: state,
                failureReason: failureReason,
                finalAnswer: finalAnswer,
                at: stamp
            )
        }
    }

    public func appendStep(taskID: UUID, _ step: NewTaskStep) async throws -> TaskStep {
        try Self.check(step.content, limit: TaskLimits.maxContentBytes, field: "Step content")
        let stamp = now()
        return try await database.writer.write { db in
            try Self.requireTask(db, taskID)
            let sequence = try Self.nextSequence(db, table: "task_steps", taskID: taskID)
            let created = TaskStep(
                taskID: taskID,
                sequence: sequence,
                kind: step.kind,
                content: step.content,
                toolName: step.toolName,
                toolCallID: step.toolCallID,
                createdAt: stamp
            )
            try db.execute(
                sql: """
                    INSERT INTO task_steps (id, task_id, sequence, kind, content, tool_name, tool_call_id,
                        created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    created.id.uuidString, taskID.uuidString, sequence, step.kind.rawValue, step.content,
                    step.toolName, step.toolCallID, stamp,
                ]
            )
            return created
        }
    }

    public func appendMessage(
        taskID: UUID,
        role: ChatMessage.Role,
        content: String,
        toolCallID: String?,
        toolCalls: [ToolCall],
        images: [ChatImage]
    ) async throws -> TaskMessage {
        try Self.check(content, limit: TaskLimits.maxContentBytes, field: "Message")
        let pictures = try Self.encodeImages(images, role: role)
        guard toolCalls.count <= TaskLimits.maxToolCallsPerMessage else {
            throw TaskStoreError.tooLarge("Tool calls")
        }
        guard toolCalls.isEmpty || role == .assistant else {
            throw TaskStoreError.invalid("Only an assistant message can carry tool calls.")
        }
        let calls: String? = toolCalls.isEmpty ? nil : try Self.encode(toolCalls)
        try Self.check(calls ?? "", limit: TaskLimits.maxToolCallsBytes, field: "Tool calls")
        let stamp = now()
        return try await database.writer.write { db in
            try Self.requireTask(db, taskID)
            let sequence = try Self.nextSequence(db, table: "task_messages", taskID: taskID)
            let created = TaskMessage(
                taskID: taskID,
                sequence: sequence,
                role: role,
                content: content,
                toolCallID: toolCallID,
                toolCalls: toolCalls,
                images: images,
                createdAt: stamp
            )
            try db.execute(
                sql: """
                    INSERT INTO task_messages (id, task_id, sequence, role, content, tool_call_id,
                        tool_calls, images, created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    created.id.uuidString, taskID.uuidString, sequence, role.rawValue, content,
                    toolCallID, calls, pictures, stamp,
                ]
            )
            return created
        }
    }

    public func recordUsage(taskID: UUID, delta: TaskUsage) async throws -> TaskRecord {
        guard delta.isNonNegative else { throw TaskStoreError.invalid("Usage cannot go down.") }
        let stamp = now()
        return try await database.writer.write { db in
            try Self.requireTask(db, taskID)
            try db.execute(
                sql: """
                    UPDATE tasks SET steps_used = steps_used + ?, tool_calls_used = tool_calls_used + ?,
                        tokens_used = tokens_used + ?, wall_clock_used = wall_clock_used + ?,
                        updated_at = ?
                    WHERE id = ?
                    """,
                arguments: [
                    delta.steps, delta.toolCalls, delta.tokens, delta.wallClockSeconds, stamp,
                    taskID.uuidString,
                ]
            )
            return try Self.fetchTask(db, id: taskID) ?? { throw TaskStoreError.taskNotFound(taskID) }()
        }
    }

    public func recordModel(taskID: UUID, _ choice: ModelChoice) async throws -> TaskRecord {
        do { try ModelID.validate(choice.modelID) } catch {
            throw TaskStoreError.invalid(error.localizedDescription)
        }
        let profile = try choice.profile.map { try Self.encode($0) }
        let stamp = now()
        return try await database.writer.write { db in
            try Self.requireTask(db, taskID)
            // Once only: a task never moves to another model (ST-009).
            try db.execute(
                sql: """
                    UPDATE tasks SET model_id = ?, model_profile = ?, updated_at = ?
                    WHERE id = ? AND model_id IS NULL
                    """,
                arguments: [choice.modelID, profile, stamp, taskID.uuidString]
            )
            return try Self.fetchTask(db, id: taskID) ?? { throw TaskStoreError.taskNotFound(taskID) }()
        }
    }

    public func recoverInterruptedTasks() async throws -> [UUID] {
        let stamp = now()
        return try await database.writer.write { db in
            let ids = try String.fetchAll(
                db,
                sql: "SELECT id FROM tasks WHERE state = 'running' ORDER BY rowid"
            ).compactMap { UUID(uuidString: $0) }
            for id in ids {
                _ = try Self.transition(
                    db,
                    taskID: id,
                    to: .failed,
                    failureReason: interruptedTaskReason,
                    finalAnswer: nil,
                    at: stamp
                )
            }
            return ids
        }
    }

    public func searchTasks(containing text: String, limit: Int) async throws -> [UUID] {
        let needle = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        // LIKE with an escape character, so % and _ in the text are matched literally.
        let pattern =
            "%"
            + String(needle.prefix(500)).replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_") + "%"
        let limit = max(1, min(limit, 1000))
        return try await database.writer.read { db in
            try String.fetchAll(
                db,
                sql: """
                    SELECT t.id FROM tasks t
                    WHERE t.request LIKE :p ESCAPE '\\' OR t.final_answer LIKE :p ESCAPE '\\'
                       OR t.failure_reason LIKE :p ESCAPE '\\'
                       OR EXISTS (SELECT 1 FROM task_steps s WHERE s.task_id = t.id
                                  AND (s.content LIKE :p ESCAPE '\\' OR s.tool_name LIKE :p ESCAPE '\\'))
                    ORDER BY t.created_at DESC, t.rowid DESC
                    LIMIT :n
                    """,
                arguments: ["p": pattern, "n": limit]
            ).compactMap(UUID.init(uuidString:))
        }
    }

    public func setProject(taskID: UUID, _ name: String?) async throws -> TaskRecord {
        let project = try TaskProject.normalize(name)
        return try await database.writer.write { db in
            guard try Self.fetchTask(db, id: taskID) != nil else { throw TaskStoreError.taskNotFound(taskID) }
            // Not `updated_at`: that orders status events, and filing a task isn't one.
            try db.execute(
                sql: "UPDATE tasks SET project = ? WHERE id = ?",
                arguments: [project, taskID.uuidString]
            )
            return try Self.fetchTask(db, id: taskID) ?? { throw TaskStoreError.taskNotFound(taskID) }()
        }
    }

    public func renameProject(_ name: String, to newName: String?) async throws -> Int {
        guard let old = try TaskProject.normalize(name) else { return 0 }
        let new = try TaskProject.normalize(newName)
        return try await database.writer.write { db in
            try db.execute(sql: "UPDATE tasks SET project = ? WHERE project = ?", arguments: [new, old])
            return db.changesCount
        }
    }

    public func deleteTask(id: UUID) async throws {
        try await database.writer.write { db in
            guard let task = try Self.fetchTask(db, id: id) else { throw TaskStoreError.taskNotFound(id) }
            guard task.state.isTerminal else { throw TaskStoreError.taskIsActive(id) }
            try db.execute(sql: "DELETE FROM tasks WHERE id = ?", arguments: [id.uuidString])
        }
    }

    // MARK: Composable transaction functions

    /// Validates and inserts a queued task inside the caller's transaction.
    public static func createTask(_ db: Database, _ new: NewTask, at stamp: Date = Date()) throws
        -> TaskRecord
    {
        guard !new.request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TaskStoreError.invalid("A task needs a request.")
        }
        try Self.check(new.request, limit: TaskLimits.maxRequestBytes, field: "Request")
        guard new.budget.isValid else {
            throw TaskStoreError.invalid("A task budget must be positive.")
        }
        let grants = try Self.encode(new.grants)
        var workspace: String?
        if let folder = new.workspace {
            guard folder.isFileURL, folder.path.hasPrefix("/") else {
                throw TaskStoreError.invalid("A task's workspace must be a folder on this Mac.")
            }
            let path = folder.standardizedFileURL.path
            try Self.check(path, limit: TaskLimits.maxWorkspacePathBytes, field: "Workspace path")
            workspace = path
        }
        // D-018: the task keeps its own copy of the agent's profile, taken in this transaction.
        guard
            let agent = try Row.fetchOne(
                db,
                sql: "SELECT * FROM agents WHERE id = ?",
                arguments: [new.agentID.uuidString]
            ).map(Self.agent(from:))
        else { throw TaskStoreError.agentNotFound(new.agentID) }
        let snapshot = try Self.encode(agent)
        if let parent = new.parentID {
            let parentExists =
                try Int.fetchOne(
                    db,
                    sql: "SELECT 1 FROM tasks WHERE id = ?",
                    arguments: [parent.uuidString]
                ) != nil
            guard parentExists else { throw TaskStoreError.parentNotFound(parent) }
        }
        if let earlierID = new.continuesTaskID {
            // RT-013: checked again here, in the transaction that creates the follow-up.
            guard let earlier = try fetchTask(db, id: earlierID) else {
                throw TaskStoreError.taskNotFound(earlierID)
            }
            guard earlier.state.isTerminal else {
                throw TaskStoreError.invalid("Only a finished task can be continued.")
            }
            guard earlier.parentID == nil, new.parentID == nil else {
                throw TaskStoreError.invalid("A delegated task cannot be continued or continue another.")
            }
            guard earlier.agentID == new.agentID else {
                throw TaskStoreError.invalid("A follow-up runs on the same agent as the task it continues.")
            }
            // D-021: a follow-up is a new submission, so it takes a fresh copy of the agent as it
            // is now (`snapshot` above), not the earlier task's copy. The earlier task keeps its own.
        } else if !new.history.isEmpty {
            throw TaskStoreError.invalid("Only a follow-up starts from an earlier conversation.")
        }
        try Self.checkHistory(new.history)
        // UAT 26 Nov: a subtask or follow-up without a project files under its parent's or
        // earlier task's.
        var project = try TaskProject.normalize(new.project)
        if project == nil, let from = new.parentID ?? new.continuesTaskID {
            project = try String.fetchOne(
                db,
                sql: "SELECT project FROM tasks WHERE id = ?",
                arguments: [from.uuidString]
            )
        }
        try db.execute(
            sql: """
                INSERT INTO tasks (id, agent_id, request, state, grants, max_steps, max_tokens,
                    max_wall_clock_seconds, parent_id, created_at, updated_at, workspace_path,
                    agent_snapshot, continues_task_id, task_type, project)
                VALUES (?, ?, ?, 'queued', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                new.id.uuidString, new.agentID.uuidString, new.request, grants,
                new.budget.maxSteps, new.budget.maxTokens, new.budget.maxWallClockSeconds,
                new.parentID?.uuidString, stamp, stamp, workspace, snapshot,
                new.continuesTaskID?.uuidString, new.taskType.rawValue, project,
            ]
        )
        if new.continuesTaskID == nil, !new.images.isEmpty {
            // rt-006: an ordinary task with attached images starts its conversation with the
            // request and its images (the loop seeds the request otherwise).
            try db.execute(
                sql: """
                    INSERT INTO task_messages (id, task_id, sequence, role, content, tool_call_id,
                        tool_calls, images, created_at)
                    VALUES (?, ?, 1, 'user', ?, NULL, NULL, ?, ?)
                    """,
                arguments: [
                    UUID().uuidString, new.id.uuidString, new.request,
                    try Self.encodeImages(new.images, role: .user), stamp,
                ]
            )
        }
        if new.continuesTaskID != nil {
            // The carried conversation, then the follow-up as the newest user message, so the loop
            // starts from exactly what the model should see.
            let turns = new.history + [ChatMessage(role: .user, content: new.request, images: new.images)]
            for (index, message) in turns.enumerated() {
                let calls: String? = message.toolCalls.isEmpty ? nil : try Self.encode(message.toolCalls)
                let pictures = try Self.encodeImages(message.images, role: message.role)
                try db.execute(
                    sql: """
                        INSERT INTO task_messages (id, task_id, sequence, role, content, tool_call_id,
                            tool_calls, images, created_at)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        UUID().uuidString, new.id.uuidString, index + 1, message.role.rawValue,
                        message.content, message.toolCallID, calls, pictures, stamp,
                    ]
                )
            }
        }
        return try Self.fetchTask(db, id: new.id) ?? { throw TaskStoreError.taskNotFound(new.id) }()
    }

    /// Carried messages get the same checks as messages appended one by one.
    private static func checkHistory(_ history: [ChatMessage]) throws {
        guard history.count <= TaskLimits.maxHistoryMessages else { throw TaskStoreError.tooLarge("History") }
        for message in history {
            guard message.role != .system else {
                throw TaskStoreError.invalid("A carried conversation has no system messages.")
            }
            try check(message.content, limit: TaskLimits.maxContentBytes, field: "Message")
            try check(message.toolCallID ?? "", limit: TaskLimits.maxToolCallIDBytes, field: "Tool call id")
            guard message.toolCalls.count <= TaskLimits.maxToolCallsPerMessage else {
                throw TaskStoreError.tooLarge("Tool calls")
            }
            guard message.toolCalls.isEmpty || message.role == .assistant else {
                throw TaskStoreError.invalid("Only an assistant message can carry tool calls.")
            }
            if !message.toolCalls.isEmpty {
                try check(
                    try encode(message.toolCalls),
                    limit: TaskLimits.maxToolCallsBytes,
                    field: "Tool calls"
                )
            }
        }
    }

    /// The legal-transition write: checks the rule against the stored state, stamps the times and
    /// returns the updated task. Call inside a transaction to compose with other writes.
    public static func transition(
        _ db: Database,
        taskID: UUID,
        to state: TaskState,
        failureReason: String? = nil,
        finalAnswer: String? = nil,
        at stamp: Date = Date()
    ) throws -> TaskRecord {
        guard let task = try fetchTask(db, id: taskID) else { throw TaskStoreError.taskNotFound(taskID) }
        guard task.state.canTransition(to: state) else {
            throw TaskStoreError.illegalTransition(taskID: taskID, from: task.state, to: state)
        }
        try check(failureReason ?? "", limit: TaskLimits.maxReasonBytes, field: "Failure reason")
        try check(finalAnswer ?? "", limit: TaskLimits.maxContentBytes, field: "Final answer")
        let startedAt = task.startedAt ?? (state == .running ? stamp : nil)
        let finishedAt = state.isTerminal ? stamp : nil
        try db.execute(
            sql: """
                UPDATE tasks SET state = ?, updated_at = ?, started_at = ?, finished_at = ?,
                    failure_reason = ?, final_answer = ?
                WHERE id = ?
                """,
            arguments: [
                state.rawValue, stamp, startedAt, finishedAt,
                state == .failed ? failureReason : nil,
                state == .completed ? finalAnswer : nil,
                taskID.uuidString,
            ]
        )
        guard let updated = try fetchTask(db, id: taskID) else { throw TaskStoreError.taskNotFound(taskID) }
        return updated
    }

    public static func fetchTask(_ db: Database, id: UUID) throws -> TaskRecord? {
        try Row.fetchOne(db, sql: "SELECT * FROM tasks WHERE id = ?", arguments: [id.uuidString])
            .map(task(from:))
    }

    /// The oldest queued task: creation order, then insertion order for equal timestamps.
    public static func nextQueued(_ db: Database) throws -> TaskRecord? {
        try Row.fetchOne(
            db,
            sql: "SELECT * FROM tasks WHERE state = 'queued' ORDER BY created_at, rowid LIMIT 1"
        ).map(task(from:))
    }

    // MARK: Helpers

    private static func requireTask(_ db: Database, _ id: UUID) throws {
        let exists =
            try Int.fetchOne(db, sql: "SELECT 1 FROM tasks WHERE id = ?", arguments: [id.uuidString]) != nil
        if !exists { throw TaskStoreError.taskNotFound(id) }
    }

    /// `table` is one of two fixed literals from this file, never caller input.
    private static func nextSequence(_ db: Database, table: StaticString, taskID: UUID) throws -> Int {
        let current =
            try Int.fetchOne(
                db,
                sql: "SELECT MAX(sequence) FROM \(table) WHERE task_id = ?",
                arguments: [taskID.uuidString]
            ) ?? 0
        return current + 1
    }

    private static func check(_ text: String, limit: Int, field: String) throws {
        if text.utf8.count > limit { throw TaskStoreError.tooLarge(field) }
    }

    private static func encode<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    /// Stored JSON is untrusted: bounded, and each element must be a known value.
    private static func decodeList<T: Decodable>(_ text: String, _ type: [T].Type, field: String) throws
        -> [T]
    {
        guard text.utf8.count <= 100_000, let data = text.data(using: .utf8) else {
            throw TaskStoreError.corrupt(field)
        }
        do { return try JSONDecoder().decode([T].self, from: data) } catch {
            throw TaskStoreError.corrupt(field)
        }
    }

    private static func decode<T: Decodable>(_ text: String, _ type: T.Type, limit: Int, field: String) throws
        -> T
    {
        guard text.utf8.count <= limit, let data = text.data(using: .utf8) else {
            throw TaskStoreError.corrupt(field)
        }
        do { return try JSONDecoder().decode(T.self, from: data) } catch {
            throw TaskStoreError.corrupt(field)
        }
    }

    private static func uuid(_ row: Row, _ column: String) throws -> UUID {
        guard let text: String = row[column], let id = UUID(uuidString: text) else {
            throw TaskStoreError.corrupt(column)
        }
        return id
    }

    private static func agent(from row: Row) throws -> AgentProfile {
        var profile = AgentProfile(
            id: try uuid(row, "id"),
            name: row["name"],
            instructions: row["instructions"],
            allowedCapabilities: Set(
                try decodeList(row["allowed_capabilities"], [Capability].self, field: "allowed_capabilities")
            ),
            skills: try decodeList(row["skills"], [String].self, field: "skills"),
            model: row["model"],
            toolset: row["toolset"],
            team: row["team"],
            contextLimit: row["context_limit"]
        )
        profile.disabledTools = Set(
            try decodeList((row["disabled_tools"] as String?) ?? "[]", [String].self, field: "disabled_tools")
        )
        return profile
    }

    private static func task(from row: Row) throws -> TaskRecord {
        guard let state = TaskState(rawValue: row["state"]) else { throw TaskStoreError.corrupt("state") }
        let budget = TaskBudget(
            maxSteps: row["max_steps"],
            maxTokens: row["max_tokens"],
            maxWallClockSeconds: row["max_wall_clock_seconds"]
        )
        let usage = TaskUsage(
            steps: row["steps_used"],
            toolCalls: row["tool_calls_used"],
            tokens: row["tokens_used"],
            wallClockSeconds: row["wall_clock_used"]
        )
        guard budget.isValid, usage.isNonNegative else { throw TaskStoreError.corrupt("budget") }
        let parent: String? = row["parent_id"]
        let workspace: String? = row["workspace_path"]
        if let workspace, !workspace.hasPrefix("/") || workspace.utf8.count > TaskLimits.maxWorkspacePathBytes
        {
            throw TaskStoreError.corrupt("workspace_path")
        }
        let continues: String? = row["continues_task_id"]
        guard let taskType = TaskType(rawValue: row["task_type"] ?? "general") else {
            throw TaskStoreError.corrupt("task_type")
        }
        let profileText: String? = row["model_profile"]
        let modelProfile = try profileText.map {
            try decode($0, ModelProfile.self, limit: 64 * 1024, field: "model_profile")
        }
        let snapshotText: String? = row["agent_snapshot"]
        let snapshot = try snapshotText.map {
            try decode($0, AgentProfile.self, limit: 1_000_000, field: "agent_snapshot")
        }
        return TaskRecord(
            id: try uuid(row, "id"),
            agentID: try uuid(row, "agent_id"),
            request: row["request"],
            state: state,
            grants: Set(try decodeList(row["grants"], [Capability].self, field: "grants")),
            budget: budget,
            usage: usage,
            parentID: try parent.map { _ in try uuid(row, "parent_id") },
            createdAt: row["created_at"],
            updatedAt: row["updated_at"],
            startedAt: row["started_at"],
            finishedAt: row["finished_at"],
            failureReason: row["failure_reason"],
            finalAnswer: row["final_answer"],
            workspace: workspace.map { URL(fileURLWithPath: $0, isDirectory: true) },
            agentSnapshot: snapshot,
            continuesTaskID: try continues.map { _ in try uuid(row, "continues_task_id") },
            taskType: taskType,
            modelID: row["model_id"],
            modelProfile: modelProfile,
            project: row["project"]
        )
    }

    private static func step(from row: Row) throws -> TaskStep {
        guard let kind = TaskStepKind(rawValue: row["kind"]) else { throw TaskStoreError.corrupt("kind") }
        return TaskStep(
            id: try uuid(row, "id"),
            taskID: try uuid(row, "task_id"),
            sequence: row["sequence"],
            kind: kind,
            content: row["content"],
            toolName: row["tool_name"],
            toolCallID: row["tool_call_id"],
            createdAt: row["created_at"]
        )
    }

    private static func message(from row: Row) throws -> TaskMessage {
        guard let role = ChatMessage.Role(rawValue: row["role"]) else { throw TaskStoreError.corrupt("role") }
        let callsText: String? = row["tool_calls"]
        let calls =
            try callsText.map {
                try decode($0, [ToolCall].self, limit: TaskLimits.maxToolCallsBytes, field: "tool_calls")
            } ?? []
        guard calls.count <= TaskLimits.maxToolCallsPerMessage else {
            throw TaskStoreError.corrupt("tool_calls")
        }
        let picturesText: String? = row["images"]
        let pictures =
            try picturesText.map { try decode($0, [ChatImage].self, limit: 64 * 1024, field: "images") } ?? []
        guard pictures.count <= TaskLimits.maxImagesPerMessage else { throw TaskStoreError.corrupt("images") }
        return TaskMessage(
            id: try uuid(row, "id"),
            taskID: try uuid(row, "task_id"),
            sequence: row["sequence"],
            role: role,
            content: row["content"],
            toolCallID: row["tool_call_id"],
            toolCalls: calls,
            images: pictures,
            createdAt: row["created_at"]
        )
    }

    /// rt-006: a message's images as JSON (nil: none). User messages only, a few at most, each a
    /// file on this Mac.
    static func encodeImages(_ images: [ChatImage], role: ChatMessage.Role) throws -> String? {
        guard !images.isEmpty else { return nil }
        guard role == .user else { throw TaskStoreError.invalid("Only a user message can carry images.") }
        guard images.count <= TaskLimits.maxImagesPerMessage else { throw TaskStoreError.tooLarge("Images") }
        guard images.allSatisfy({ $0.file.isFileURL && $0.file.path.hasPrefix("/") }) else {
            throw TaskStoreError.invalid("An image must be a file on this Mac.")
        }
        return try encode(images)
    }
}
