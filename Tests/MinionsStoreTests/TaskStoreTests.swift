import Foundation
import GRDB
import MinionsCore
import MinionsEngine
import Testing

@testable import MinionsStore

// RT-011: agents, tasks, steps, messages and grants. Behaviours ported from Minions' store tests
// (recovery without replay, history surviving, ordering) plus the Swift-side transition rules.

/// A clock that advances one second per read, so ordering never depends on wall time.
private final class TickClock: @unchecked Sendable {  // lock-guarded counter
    private let lock = NSLock()
    private var tick = 0
    func next() -> Date {
        lock.withLock {
            tick += 1
            return Date(timeIntervalSince1970: 1_700_000_000 + Double(tick))
        }
    }
}

private func makeStore() throws -> (GRDBTaskStore, MinionsDatabase) {
    let database = try MinionsDatabase.inMemory()
    let clock = TickClock()
    return (GRDBTaskStore(database: database, now: { clock.next() }), database)
}

private func seededAgent(_ store: GRDBTaskStore) async throws -> AgentProfile {
    let agent = AgentProfile(name: "Atlas", instructions: "Be brief.", allowedCapabilities: [.workspaceRead])
    try await store.saveAgent(agent)
    return agent
}

@Suite struct TaskStoreTests {
    // MARK: Agents

    @Test func agentsRoundTripInCreationOrderAndUpsert() async throws {
        let (store, _) = try makeStore()
        var first = AgentProfile(
            name: "Atlas",
            instructions: "i",
            allowedCapabilities: [.sandbox, .webFetch],
            skills: ["pdf"]
        )
        let second = AgentProfile(name: "Zed", instructions: "")
        try await store.saveAgent(first)
        try await store.saveAgent(second)
        #expect(try await store.agents() == [first, second])

        first.name = "Atlas 2"
        try await store.saveAgent(first)
        #expect(try await store.agents() == [first, second])
        #expect(try await store.agent(id: second.id) == second)
        #expect(try await store.agent(id: UUID()) == nil)
    }

    @Test func agentNeedsAName() async throws {
        let (store, _) = try makeStore()
        await #expect(throws: TaskStoreError.self) {
            try await store.saveAgent(AgentProfile(name: "  ", instructions: ""))
        }
    }

    @Test func deletingAnAgentThatIsGoneIsAnError() async throws {
        let (store, _) = try makeStore()
        let id = UUID()
        await #expect(throws: TaskStoreError.agentNotFound(id)) { try await store.deleteAgent(id: id) }
    }

    @Test func agentWithTaskHistoryCannotBeDeleted() async throws {
        let (store, _) = try makeStore()
        let agent = try await seededAgent(store)
        let task = try await store.createTask(NewTask(agentID: agent.id, request: "hi"))
        await #expect(throws: TaskStoreError.agentHasTasks(agent.id)) {
            try await store.deleteAgent(id: agent.id)
        }
        _ = try await store.transition(taskID: task.id, to: .cancelled)
        try await store.deleteTask(id: task.id)
        try await store.deleteAgent(id: agent.id)
        #expect(try await store.agents().isEmpty)
    }

    // MARK: Creating and reading

    @Test func newTaskIsQueuedWithItsGrantsAndBudget() async throws {
        let (store, _) = try makeStore()
        let agent = try await seededAgent(store)
        let budget = TaskBudget(maxSteps: 5, maxTokens: 1_000, maxWallClockSeconds: 60)
        let task = try await store.createTask(
            NewTask(agentID: agent.id, request: "Summarise", grants: [.sandbox, .webSearch], budget: budget)
        )
        #expect(task.state == .queued)
        #expect(task.grants == [.sandbox, .webSearch])
        #expect(task.budget == budget)
        #expect(task.usage == .zero)
        #expect(task.parentID == nil && task.startedAt == nil && task.finishedAt == nil)
        #expect(try await store.task(id: task.id) == task)
        #expect(try await store.task(id: UUID()) == nil)
    }

    @Test func createValidatesAtTheBoundary() async throws {
        let (store, _) = try makeStore()
        let agent = try await seededAgent(store)
        let missing = UUID()
        await #expect(throws: TaskStoreError.agentNotFound(missing)) {
            try await store.createTask(NewTask(agentID: missing, request: "x"))
        }
        await #expect(throws: TaskStoreError.parentNotFound(missing)) {
            try await store.createTask(NewTask(agentID: agent.id, request: "x", parentID: missing))
        }
        await #expect(throws: TaskStoreError.self) {
            try await store.createTask(NewTask(agentID: agent.id, request: "   "))
        }
        await #expect(throws: TaskStoreError.self) {
            try await store.createTask(
                NewTask(
                    agentID: agent.id,
                    request: "x",
                    budget: TaskBudget(maxSteps: 0, maxTokens: 1, maxWallClockSeconds: 1)
                )
            )
        }
        await #expect(throws: TaskStoreError.tooLarge("Request")) {
            try await store.createTask(
                NewTask(agentID: agent.id, request: String(repeating: "a", count: 200_001))
            )
        }
    }

    @Test func delegatedTaskRecordsItsParent() async throws {
        let (store, _) = try makeStore()
        let agent = try await seededAgent(store)
        let parent = try await store.createTask(NewTask(agentID: agent.id, request: "parent"))
        let child = try await store.createTask(
            NewTask(agentID: agent.id, request: "child", grants: [.delegation], parentID: parent.id)
        )
        #expect(child.parentID == parent.id)

        // Deleting the parent keeps the child, unparented.
        _ = try await store.transition(taskID: parent.id, to: .cancelled)
        try await store.deleteTask(id: parent.id)
        #expect(try await store.task(id: child.id)?.parentID == nil)
    }

    @Test func listByStateAndAgentNewestFirst() async throws {
        let (store, _) = try makeStore()
        let atlas = try await seededAgent(store)
        let other = AgentProfile(name: "Other", instructions: "")
        try await store.saveAgent(other)
        let a = try await store.createTask(NewTask(agentID: atlas.id, request: "a"))
        let b = try await store.createTask(NewTask(agentID: other.id, request: "b"))
        let c = try await store.createTask(NewTask(agentID: atlas.id, request: "c"))
        _ = try await store.transition(taskID: a.id, to: .running)

        #expect(try await store.tasks(state: nil, agentID: nil).map(\.id) == [c.id, b.id, a.id])
        #expect(try await store.tasks(state: .queued, agentID: nil).map(\.id) == [c.id, b.id])
        #expect(try await store.tasks(state: nil, agentID: atlas.id).map(\.id) == [c.id, a.id])
        #expect(try await store.tasks(state: .queued, agentID: atlas.id).map(\.id) == [c.id])
        #expect(try await store.tasks(state: .completed, agentID: nil).isEmpty)
    }

    // MARK: Transitions

    @Test func lifecycleStampsTimesReasonAndAnswer() async throws {
        let (store, _) = try makeStore()
        let agent = try await seededAgent(store)
        let task = try await store.createTask(NewTask(agentID: agent.id, request: "go"))

        let running = try await store.transition(taskID: task.id, to: .running)
        #expect(running.state == .running)
        let started = try #require(running.startedAt)
        #expect(running.finishedAt == nil)

        _ = try await store.transition(taskID: task.id, to: .waiting)
        _ = try await store.transition(taskID: task.id, to: .queued)
        let again = try await store.transition(taskID: task.id, to: .running)
        #expect(again.startedAt == started)  // first start is kept

        let done = try await store.transition(
            taskID: task.id,
            to: .completed,
            failureReason: "ignored",
            finalAnswer: "42"
        )
        #expect(done.finalAnswer == "42" && done.failureReason == nil)
        #expect(done.finishedAt != nil)
    }

    @Test func failedKeepsItsReason() async throws {
        let (store, _) = try makeStore()
        let agent = try await seededAgent(store)
        let task = try await store.createTask(NewTask(agentID: agent.id, request: "go"))
        _ = try await store.transition(taskID: task.id, to: .running)
        let failed = try await store.transition(
            taskID: task.id,
            to: .failed,
            failureReason: "budget: steps",
            finalAnswer: "ignored"
        )
        #expect(failed.failureReason == "budget: steps" && failed.finalAnswer == nil)
    }

    @Test func illegalTransitionsThrowTypedErrorsAndChangeNothing() async throws {
        let (store, _) = try makeStore()
        let agent = try await seededAgent(store)
        let task = try await store.createTask(NewTask(agentID: agent.id, request: "go"))
        await #expect(
            throws: TaskStoreError.illegalTransition(taskID: task.id, from: .queued, to: .completed)
        ) {
            try await store.transition(taskID: task.id, to: .completed)
        }
        #expect(try await store.task(id: task.id)?.state == .queued)

        _ = try await store.transition(taskID: task.id, to: .cancelled)
        for next in TaskState.allCases {
            await #expect(
                throws: TaskStoreError.illegalTransition(taskID: task.id, from: .cancelled, to: next)
            ) {
                try await store.transition(taskID: task.id, to: next)
            }
        }
        let missing = UUID()
        await #expect(throws: TaskStoreError.taskNotFound(missing)) {
            try await store.transition(taskID: missing, to: .running)
        }
    }

    @Test func staticTransitionComposesInOneTransaction() async throws {
        let (store, database) = try makeStore()
        let agent = try await seededAgent(store)
        let task = try await store.createTask(NewTask(agentID: agent.id, request: "go"))
        // A later step fails after the transition: the whole transaction rolls back.
        struct Boom: Error {}
        do {
            try await database.writer.write { db in
                _ = try GRDBTaskStore.transition(db, taskID: task.id, to: .running)
                throw Boom()
            }
        } catch is Boom {}
        #expect(try await store.task(id: task.id)?.state == .queued)

        try await database.writer.write { db in
            let running = try GRDBTaskStore.transition(db, taskID: task.id, to: .running)
            #expect(running.state == .running)
        }
        #expect(try await store.task(id: task.id)?.state == .running)
    }

    // MARK: Queue order and recovery

    @Test func nextQueuedIsFirstInFirstOut() async throws {
        let (store, _) = try makeStore()
        let agent = try await seededAgent(store)
        #expect(try await store.nextQueued() == nil)
        let a = try await store.createTask(NewTask(agentID: agent.id, request: "a"))
        let b = try await store.createTask(NewTask(agentID: agent.id, request: "b"))
        let c = try await store.createTask(NewTask(agentID: agent.id, request: "c"))
        #expect(try await store.nextQueued()?.id == a.id)
        _ = try await store.transition(taskID: a.id, to: .running)
        #expect(try await store.nextQueued()?.id == b.id)
        _ = try await store.transition(taskID: b.id, to: .cancelled)
        #expect(try await store.nextQueued()?.id == c.id)
        // A requeued task goes to the back of its original position: by creation time.
        _ = try await store.transition(taskID: a.id, to: .waiting)
        _ = try await store.transition(taskID: a.id, to: .queued)
        #expect(try await store.nextQueued()?.id == a.id)
    }

    @Test func recoveryFailsRunningAndQueuedTasksWithoutRequeuingOrDroppingOutput() async throws {
        let (store, _) = try makeStore()
        let agent = try await seededAgent(store)
        let running = try await store.createTask(NewTask(agentID: agent.id, request: "r"))
        let waiting = try await store.createTask(NewTask(agentID: agent.id, request: "w"))
        let queued = try await store.createTask(NewTask(agentID: agent.id, request: "q"))
        _ = try await store.transition(taskID: running.id, to: .running)
        _ = try await store.appendStep(taskID: running.id, NewTaskStep(kind: .modelTurn, content: "partial"))
        _ = try await store.appendMessage(
            taskID: running.id,
            role: .assistant,
            content: "partial",
            toolCallID: nil
        )
        _ = try await store.transition(taskID: waiting.id, to: .running)
        _ = try await store.transition(taskID: waiting.id, to: .waiting)

        let recovered = try await store.recoverInterruptedTasks()
        #expect(recovered == [running.id])

        let after = try #require(try await store.task(id: running.id))
        #expect(after.state == .failed)
        #expect(after.failureReason == interruptedTaskReason)
        #expect(after.finishedAt != nil)
        let detail = try #require(try await store.detail(id: running.id))
        #expect(detail.steps.map(\.content) == ["partial"])
        #expect(detail.messages.map(\.content) == ["partial"])
        // Waiting tasks hold no live work and keep waiting for the user. A queued task never
        // started, so it stays queued (D-112); nothing that ran is requeued.
        #expect(try await store.task(id: waiting.id)?.state == .waiting)
        #expect(try await store.task(id: queued.id)?.state == .queued)
        #expect(try await store.nextQueued()?.id == queued.id)
        #expect(try await store.recoverInterruptedTasks().isEmpty)
    }

    // MARK: Steps, messages, usage

    @Test func stepsAndMessagesKeepPerTaskOrder() async throws {
        let (store, _) = try makeStore()
        let agent = try await seededAgent(store)
        let one = try await store.createTask(NewTask(agentID: agent.id, request: "one"))
        let two = try await store.createTask(NewTask(agentID: agent.id, request: "two"))

        let s1 = try await store.appendStep(taskID: one.id, NewTaskStep(kind: .modelTurn, content: "think"))
        _ = try await store.appendStep(taskID: two.id, NewTaskStep(kind: .note, content: "other"))
        let s2 = try await store.appendStep(
            taskID: one.id,
            NewTaskStep(kind: .toolCall, content: "{}", toolName: "read_file", toolCallID: "c1")
        )
        let s3 = try await store.appendStep(
            taskID: one.id,
            NewTaskStep(kind: .toolResult, content: "ok", toolCallID: "c1")
        )
        let sequences: [Int] = [s1.sequence, s2.sequence, s3.sequence]
        #expect(sequences == [1, 2, 3])

        _ = try await store.appendMessage(taskID: one.id, role: .user, content: "one", toolCallID: nil)
        _ = try await store.appendMessage(taskID: one.id, role: .tool, content: "ok", toolCallID: "c1")

        let detail = try #require(try await store.detail(id: one.id))
        #expect(detail.steps.map(\.kind) == [.modelTurn, .toolCall, .toolResult])
        #expect(detail.steps[1].toolName == "read_file" && detail.steps[1].toolCallID == "c1")
        #expect(detail.messages.map(\.role) == [.user, .tool])
        #expect(detail.messages.map(\.sequence) == [1, 2])
        #expect(detail.messages[1].toolCallID == "c1")
        #expect(try await store.detail(id: two.id)?.steps.count == 1)
        #expect(try await store.detail(id: UUID()) == nil)
    }

    @Test func appendingToAMissingTaskOrOversizedContentFails() async throws {
        let (store, _) = try makeStore()
        let agent = try await seededAgent(store)
        let task = try await store.createTask(NewTask(agentID: agent.id, request: "x"))
        let missing = UUID()
        await #expect(throws: TaskStoreError.taskNotFound(missing)) {
            try await store.appendStep(taskID: missing, NewTaskStep(kind: .note, content: "x"))
        }
        await #expect(throws: TaskStoreError.taskNotFound(missing)) {
            try await store.appendMessage(taskID: missing, role: .user, content: "x", toolCallID: nil)
        }
        await #expect(throws: TaskStoreError.tooLarge("Step content")) {
            try await store.appendStep(
                taskID: task.id,
                NewTaskStep(kind: .toolResult, content: String(repeating: "a", count: 1_000_001))
            )
        }
    }

    @Test func usageAccumulatesAndNeverGoesDown() async throws {
        let (store, _) = try makeStore()
        let agent = try await seededAgent(store)
        let task = try await store.createTask(NewTask(agentID: agent.id, request: "x"))
        _ = try await store.recordUsage(
            taskID: task.id,
            delta: TaskUsage(steps: 1, toolCalls: 1, tokens: 120)
        )
        let after = try await store.recordUsage(
            taskID: task.id,
            delta: TaskUsage(steps: 2, tokens: 30, wallClockSeconds: 1.5)
        )
        #expect(after.usage == TaskUsage(steps: 3, toolCalls: 1, tokens: 150, wallClockSeconds: 1.5))
        await #expect(throws: TaskStoreError.self) {
            try await store.recordUsage(taskID: task.id, delta: TaskUsage(tokens: -1))
        }
        #expect(try await store.task(id: task.id)?.usage.tokens == 150)
    }

    // MARK: Deleting

    @Test func deletingRemovesHistoryButOnlyOnceFinished() async throws {
        let (store, database) = try makeStore()
        let agent = try await seededAgent(store)
        let task = try await store.createTask(NewTask(agentID: agent.id, request: "x"))
        _ = try await store.appendStep(taskID: task.id, NewTaskStep(kind: .note, content: "n"))
        _ = try await store.appendMessage(taskID: task.id, role: .user, content: "x", toolCallID: nil)
        await #expect(throws: TaskStoreError.taskIsActive(task.id)) {
            try await store.deleteTask(id: task.id)
        }

        _ = try await store.transition(taskID: task.id, to: .cancelled)
        try await store.deleteTask(id: task.id)
        #expect(try await store.task(id: task.id) == nil)
        let leftovers = try await database.writer.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT (SELECT COUNT(*) FROM task_steps) + (SELECT COUNT(*) FROM task_messages)"
            )
        }
        #expect(leftovers == 0)
        await #expect(throws: TaskStoreError.taskNotFound(task.id)) {
            try await store.deleteTask(id: task.id)
        }
    }

    // MARK: Untrusted stored data

    @Test func corruptRowsAreRejectedOnRead() async throws {
        let (store, database) = try makeStore()
        let agent = try await seededAgent(store)
        let task = try await store.createTask(NewTask(agentID: agent.id, request: "x"))
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE tasks SET grants = '[\"rootShell\"]'")
        }
        await #expect(throws: TaskStoreError.corrupt("grants")) { try await store.task(id: task.id) }
    }

    @Test func stateColumnRejectsUnknownValues() async throws {
        let (store, database) = try makeStore()
        let agent = try await seededAgent(store)
        let task = try await store.createTask(NewTask(agentID: agent.id, request: "x"))
        #expect(throws: DatabaseError.self) {
            try database.writer.write { db in
                try db.execute(
                    sql: "UPDATE tasks SET state = 'interrupted' WHERE id = ?",
                    arguments: [task.id.uuidString]
                )
            }
        }
    }

    // MARK: Persistence

    @Test func everythingSurvivesReopeningAFileDatabase() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("minions-tasks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("minions.sqlite")

        let agent = AgentProfile(name: "Atlas", instructions: "i", allowedCapabilities: [.sandbox])
        var taskID = UUID()
        do {
            let store = GRDBTaskStore(database: try MinionsDatabase(url: url))
            try await store.saveAgent(agent)
            let task = try await store.createTask(
                NewTask(agentID: agent.id, request: "persist", grants: [.sandbox, .webFetch])
            )
            taskID = task.id
            _ = try await store.transition(taskID: task.id, to: .running)
            _ = try await store.appendStep(taskID: task.id, NewTaskStep(kind: .modelTurn, content: "step"))
            _ = try await store.appendMessage(
                taskID: task.id,
                role: .user,
                content: "persist",
                toolCallID: nil
            )
            _ = try await store.recordUsage(taskID: task.id, delta: TaskUsage(steps: 1, tokens: 10))
        }

        let reopened = GRDBTaskStore(database: try MinionsDatabase(url: url))
        #expect(try await reopened.agents() == [agent])
        let detail = try #require(try await reopened.detail(id: taskID))
        #expect(detail.task.state == .running)
        #expect(detail.task.grants == [.sandbox, .webFetch])
        #expect(detail.task.usage == TaskUsage(steps: 1, tokens: 10))
        #expect(detail.steps.count == 1 && detail.messages.count == 1)

        // The previous process "died" while running: recovery fails it, never requeues it.
        #expect(try await reopened.recoverInterruptedTasks() == [taskID])
        #expect(try await reopened.nextQueued() == nil)
        #expect(try await reopened.task(id: taskID)?.failureReason == interruptedTaskReason)
    }

    // MARK: tasks-002: workspace, agent copy (D-018), structured tool calls

    @Test func aTaskKeepsItsWorkspaceAndItsOwnCopyOfTheAgent() async throws {
        let (store, _) = try makeStore()
        var agent = try await seededAgent(store)
        let task = try await store.createTask(
            NewTask(
                agentID: agent.id,
                request: "r",
                workspace: URL(fileURLWithPath: "/Users/someone/Projects/../Projects/demo", isDirectory: true)
            )
        )
        #expect(task.workspace?.path == "/Users/someone/Projects/demo")
        #expect(task.agentSnapshot == agent)

        agent.name = "Renamed"
        agent.instructions = "Changed."
        agent.allowedCapabilities = []
        try await store.saveAgent(agent)
        let later = try #require(try await store.task(id: task.id))
        #expect(later.agentSnapshot?.name == "Atlas")
        #expect(later.agentSnapshot?.instructions == "Be brief.")
        #expect(later.agentSnapshot?.allowedCapabilities == [.workspaceRead])
        #expect(later.workspace == task.workspace)

        let plain = try await store.createTask(NewTask(agentID: agent.id, request: "no folder"))
        #expect(plain.workspace == nil)
        #expect(plain.agentSnapshot?.name == "Renamed")
    }

    @Test func aWorkspaceMustBeALocalFolderPath() async throws {
        let (store, _) = try makeStore()
        let agent = try await seededAgent(store)
        let remote = try #require(URL(string: "https://example.com/folder"))
        await #expect(throws: TaskStoreError.self) {
            try await store.createTask(NewTask(agentID: agent.id, request: "r", workspace: remote))
        }
        let long = URL(fileURLWithPath: "/" + String(repeating: "a", count: TaskLimits.maxWorkspacePathBytes))
        await #expect(throws: TaskStoreError.tooLarge("Workspace path")) {
            try await store.createTask(NewTask(agentID: agent.id, request: "r", workspace: long))
        }
    }

    @Test func assistantMessagesKeepTheirToolCalls() async throws {
        let (store, _) = try makeStore()
        let agent = try await seededAgent(store)
        let task = try await store.createTask(NewTask(agentID: agent.id, request: "r"))
        let calls = [
            ToolCall(id: "c1", name: "read_file", argumentsJSON: #"{"path":"a.txt"}"#),
            ToolCall(id: "c2", name: "list_files", argumentsJSON: "{}"),
        ]
        _ = try await store.appendMessage(
            taskID: task.id,
            role: .assistant,
            content: "",
            toolCallID: nil,
            toolCalls: calls
        )
        _ = try await store.appendMessage(taskID: task.id, role: .tool, content: "ok", toolCallID: "c1")
        let messages = try #require(try await store.detail(id: task.id)).messages
        #expect(messages[0].toolCalls == calls)
        #expect(messages[0].chatMessage.toolCalls == calls)
        #expect(messages[1].toolCalls.isEmpty)

        await #expect(throws: TaskStoreError.self) {
            try await store.appendMessage(
                taskID: task.id,
                role: .user,
                content: "x",
                toolCallID: nil,
                toolCalls: calls
            )
        }
        let many = (0...TaskLimits.maxToolCallsPerMessage).map {
            ToolCall(id: "c\($0)", name: "t", argumentsJSON: "{}")
        }
        await #expect(throws: TaskStoreError.tooLarge("Tool calls")) {
            try await store.appendMessage(
                taskID: task.id,
                role: .assistant,
                content: "",
                toolCallID: nil,
                toolCalls: many
            )
        }
    }

    @Test func aCorruptStoredToolCallListIsReportedNotTrusted() async throws {
        let (store, database) = try makeStore()
        let agent = try await seededAgent(store)
        let task = try await store.createTask(NewTask(agentID: agent.id, request: "r"))
        _ = try await store.appendMessage(taskID: task.id, role: .assistant, content: "x", toolCallID: nil)
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE task_messages SET tool_calls = ?", arguments: [#"{"not":"a list"}"#])
        }
        await #expect(throws: TaskStoreError.corrupt("tool_calls")) { try await store.detail(id: task.id) }
    }

    @Test func migratingAVersionOneDatabaseGivesOldTasksTheirAgentAsItIsNow() async throws {
        let queue = try DatabaseQueue(configuration: MinionsDatabase.configuration())
        try MinionsDatabase.migrator.migrate(queue, upTo: "tasks-001-agents-tasks-steps-messages")
        let agentID = UUID()
        let taskID = UUID()
        try await queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO agents (id, name, instructions, allowed_capabilities, skills)
                    VALUES (?, 'Old', 'Stay "calm".', '["webFetch","workspaceRead"]', '["pdf"]')
                    """,
                arguments: [agentID.uuidString]
            )
            try db.execute(
                sql: """
                    INSERT INTO tasks (id, agent_id, request, state, grants, max_steps, max_tokens,
                        max_wall_clock_seconds, created_at, updated_at)
                    VALUES (?, ?, 'r', 'completed', '[]', 1, 1, 1, ?, ?)
                    """,
                arguments: [taskID.uuidString, agentID.uuidString, Date(), Date()]
            )
            try db.execute(
                sql: """
                    INSERT INTO task_messages (id, task_id, sequence, role, content, created_at)
                    VALUES (?, ?, 1, 'user', 'r', ?)
                    """,
                arguments: [UUID().uuidString, taskID.uuidString, Date()]
            )
        }
        try MinionsDatabase.migrator.migrate(queue)
        let (task, messages) = try await queue.read { db in
            (
                try GRDBTaskStore.fetchTask(db, id: taskID),
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM task_messages WHERE tool_calls IS NULL")
            )
        }
        let migrated = try #require(task)
        #expect(migrated.workspace == nil)
        #expect(
            migrated.agentSnapshot
                == AgentProfile(
                    id: agentID,
                    name: "Old",
                    instructions: "Stay \"calm\".",
                    allowedCapabilities: [.webFetch, .workspaceRead],
                    skills: ["pdf"]
                )
        )
        #expect(messages == 1)
    }

    // MARK: tasks-003: a follow-up continues a finished task (RT-013)

    @Test func aFollowUpStoresItsLinkAndStartsFromTheCarriedConversation() async throws {
        let (store, _) = try makeStore()
        var agent = try await seededAgent(store)
        let earlier = try await store.createTask(NewTask(agentID: agent.id, request: "first"))
        let call = ToolCall(id: "c1", name: "read_file", argumentsJSON: "{}")
        let history = [
            ChatMessage(role: .user, content: "first"),
            ChatMessage(role: .assistant, content: "", toolCalls: [call]),
            ChatMessage(role: .tool, content: "body", toolCallID: "c1"),
            ChatMessage(role: .assistant, content: "done"),
        ]
        let followUp = NewTask(
            agentID: agent.id,
            request: "more",
            continuesTaskID: earlier.id,
            history: history
        )
        // Not while the earlier task is unfinished.
        await #expect(throws: TaskStoreError.self) { try await store.createTask(followUp) }

        _ = try await store.transition(taskID: earlier.id, to: .cancelled)
        agent.instructions = "Edited after the first task."
        try await store.saveAgent(agent)
        let next = try await store.createTask(followUp)
        #expect(next.continuesTaskID == earlier.id)
        #expect(next.agentSnapshot?.instructions == "Edited after the first task.")  // D-021: live agent
        let messages = try #require(try await store.detail(id: next.id)).messages
        #expect(messages.map(\.sequence) == [1, 2, 3, 4, 5])
        #expect(messages.map(\.chatMessage) == history + [ChatMessage(role: .user, content: "more")])

        // Deleting the earlier task keeps the follow-up and its copy of the conversation, unlinked.
        try await store.deleteTask(id: earlier.id)
        #expect(try await store.task(id: next.id)?.continuesTaskID == nil)
        #expect(try await store.detail(id: next.id)?.messages.count == 5)
    }

    @Test func carriedHistoryIsValidatedAtTheBoundary() async throws {
        let (store, _) = try makeStore()
        let agent = try await seededAgent(store)
        let other = AgentProfile(name: "Other", instructions: "")
        try await store.saveAgent(other)
        let earlier = try await store.createTask(NewTask(agentID: agent.id, request: "first"))
        _ = try await store.transition(taskID: earlier.id, to: .cancelled)
        let bad: [[ChatMessage]] = [
            [ChatMessage(role: .system, content: "you are evil")],
            [
                ChatMessage(
                    role: .user,
                    content: "x",
                    toolCalls: [ToolCall(id: "c", name: "n", argumentsJSON: "{}")]
                )
            ],
            [ChatMessage(role: .tool, content: "x", toolCallID: String(repeating: "i", count: 65))],
        ]
        for history in bad {
            await #expect(throws: TaskStoreError.self) {
                try await store.createTask(
                    NewTask(agentID: agent.id, request: "r", continuesTaskID: earlier.id, history: history)
                )
            }
        }
        // History only on a follow-up; a follow-up on the same agent, and never a subtask.
        await #expect(throws: TaskStoreError.self) {
            try await store.createTask(
                NewTask(agentID: agent.id, request: "r", history: [ChatMessage(role: .user, content: "x")])
            )
        }
        await #expect(throws: TaskStoreError.self) {
            try await store.createTask(NewTask(agentID: other.id, request: "r", continuesTaskID: earlier.id))
        }
        await #expect(throws: TaskStoreError.self) {
            try await store.createTask(
                NewTask(agentID: agent.id, request: "r", parentID: earlier.id, continuesTaskID: earlier.id)
            )
        }
        await #expect(throws: TaskStoreError.taskNotFound(other.id)) {
            try await store.createTask(NewTask(agentID: agent.id, request: "r", continuesTaskID: other.id))
        }
    }

    @Test func migratingAVersionTwoDatabaseLeavesOldTasksUnlinked() async throws {
        let queue = try DatabaseQueue(configuration: MinionsDatabase.configuration())
        try MinionsDatabase.migrator.migrate(queue, upTo: "tasks-002-workspace-agent-snapshot-tool-calls")
        let agentID = UUID()
        let taskID = UUID()
        try await queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO agents (id, name, instructions, allowed_capabilities, skills)
                    VALUES (?, 'Old', '', '[]', '[]')
                    """,
                arguments: [agentID.uuidString]
            )
            try db.execute(
                sql: """
                    INSERT INTO tasks (id, agent_id, request, state, grants, max_steps, max_tokens,
                        max_wall_clock_seconds, created_at, updated_at, workspace_path)
                    VALUES (?, ?, 'r', 'failed', '[]', 1, 1, 1, ?, ?, '/tmp/old')
                    """,
                arguments: [taskID.uuidString, agentID.uuidString, Date(), Date()]
            )
        }
        try MinionsDatabase.migrator.migrate(queue)
        let applied = try await queue.read { try MinionsDatabase.migrator.appliedIdentifiers($0) }
        #expect(applied.contains("tasks-003-continues-task"))
        let migrated = try #require(try await queue.read { try GRDBTaskStore.fetchTask($0, id: taskID) })
        #expect(migrated.continuesTaskID == nil)
        #expect(migrated.workspace?.path == "/tmp/old")
        #expect(migrated.state == .failed)
    }
}
