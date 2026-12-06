import Foundation
import GRDB
import MinionsCore
import MinionsEngine
import Testing

@testable import MinionsStore

// RT-011 + OB-001 + ST-007: a task change, its status event and its audit entry are one transaction.

private struct Fixture {
    let database: MinionsDatabase
    let tasks: GRDBTaskStore
    let outbox: GRDBStatusOutbox
    let audit: GRDBAuditLog
    let ledger: TaskLedger
    let agent: AgentProfile

    init() async throws {
        database = try MinionsDatabase.inMemory()
        tasks = GRDBTaskStore(database: database)
        outbox = GRDBStatusOutbox(database: database)
        audit = GRDBAuditLog(database: database)
        ledger = TaskLedger(database: database, outbox: outbox)
        agent = AgentProfile(name: "Atlas", instructions: "Be brief.")
        try await tasks.saveAgent(agent)
    }

    func auditEntries() async throws -> [AuditEntry] {
        try await audit.entries(matching: AuditFilter(), before: nil, limit: 100).reversed()
    }
}

@Suite struct TaskLedgerTests {
    @Test func creatingATaskWritesItsEventAndAuditEntry() async throws {
        let f = try await Fixture()
        let task = try await f.ledger.create(NewTask(agentID: f.agent.id, request: "secret plan"), by: .user)

        let events = try await f.outbox.events(after: 0, limit: 10)
        #expect(events.map(\.taskID) == [task.id])
        #expect(events.map(\.event) == [.queued])
        #expect(events.map(\.state) == [.queued])
        let entries = try await f.auditEntries()
        #expect(entries.map(\.action) == [.taskCreated])
        #expect(entries.first?.taskID == task.id)
        #expect(entries.first?.actor == .user)
        #expect(entries.first?.detail.values == ["to": .string("queued")])
        #expect(try await f.audit.verify().isIntact)
    }

    @Test func aDelegatedTaskIsAuditedAsDelegated() async throws {
        let f = try await Fixture()
        let parent = try await f.ledger.create(NewTask(agentID: f.agent.id, request: "p"), by: .user)
        let actor = AuditActor.agent(id: f.agent.id, name: f.agent.name)
        let child = try await f.ledger.create(
            NewTask(agentID: f.agent.id, request: "c", parentID: parent.id),
            by: actor
        )
        #expect(try await f.auditEntries().map(\.action) == [.taskCreated, .taskDelegated])
        #expect(try await f.outbox.events(after: 1, limit: 10).first?.parentID == parent.id)
        #expect(child.parentID == parent.id)
    }

    @Test func aWholeLifecycleIsMirroredInOrder() async throws {
        let f = try await Fixture()
        let task = try await f.ledger.create(NewTask(agentID: f.agent.id, request: "r"), by: .user)
        _ = try await f.ledger.move(taskID: task.id, to: .running, by: .system)
        _ = try await f.ledger.move(taskID: task.id, to: .waiting, by: .system)
        _ = try await f.ledger.move(taskID: task.id, to: .queued, by: .user)
        _ = try await f.ledger.move(taskID: task.id, to: .running, by: .system)
        let done = try await f.ledger.move(
            taskID: task.id,
            to: .completed,
            reason: nil,
            failureReason: nil,
            finalAnswer: "the answer",
            by: .system
        )
        #expect(done.finalAnswer == "the answer")

        let events = try await f.outbox.events(after: 0, limit: 10)
        #expect(events.map(\.state) == [.queued, .running, .waiting, .queued, .running, .completed])
        #expect(events.map(\.sequence) == [1, 2, 3, 4, 5, 6])
        #expect(events.map(\.reason) == [nil, nil, .user, nil, nil, nil])
        let entries = try await f.auditEntries()
        #expect(
            entries.map(\.action)
                == [.taskCreated, .runStarted, .taskMoved, .taskMoved, .runStarted, .runFinished]
        )
        #expect(entries.last?.detail.values == ["from": .string("running"), "to": .string("completed")])
        #expect(try await f.audit.verify().isIntact)
    }

    @Test func textsNeverReachEventsOrTheAudit() async throws {
        let f = try await Fixture()
        let task = try await f.ledger.create(NewTask(agentID: f.agent.id, request: "REQUEST-TEXT"), by: .user)
        _ = try await f.ledger.move(taskID: task.id, to: .running, by: .system)
        _ = try await f.ledger.move(
            taskID: task.id,
            to: .failed,
            reason: nil,
            failureReason: "FAILURE-TEXT",
            finalAnswer: nil,
            by: .system
        )
        let events = try JSONEncoder().encode(try await f.outbox.events(after: 0, limit: 10))
        let entries = try JSONEncoder().encode(try await f.auditEntries())
        for blob in [events, entries] {
            let text = String(decoding: blob, as: UTF8.self)
            #expect(!text.contains("REQUEST-TEXT"))
            #expect(!text.contains("FAILURE-TEXT"))
        }
        #expect(try await f.auditEntries().last?.outcome == .error)
    }

    @Test func anIllegalMoveWritesNothing() async throws {
        let f = try await Fixture()
        let task = try await f.ledger.create(NewTask(agentID: f.agent.id, request: "r"), by: .user)
        await #expect(throws: TaskStoreError.self) {
            _ = try await f.ledger.move(taskID: task.id, to: .completed, by: .system)
        }
        #expect(try await f.outbox.events(after: 0, limit: 10).count == 1)
        #expect(try await f.auditEntries().count == 1)
        #expect(try await f.tasks.task(id: task.id)?.state == .queued)
    }

    @Test func aFailedAuditAppendRollsBackTheTaskAndItsEvent() async throws {
        let f = try await Fixture()
        let task = try await f.ledger.create(NewTask(agentID: f.agent.id, request: "r"), by: .user)
        try await f.database.writer.write { try $0.execute(sql: "DROP TABLE audit_entries") }

        await #expect(throws: (any Error).self) {
            _ = try await f.ledger.move(taskID: task.id, to: .running, by: .system)
        }
        #expect(try await f.tasks.task(id: task.id)?.state == .queued)
        #expect(try await f.outbox.events(after: 0, limit: 10).map(\.state) == [.queued])
    }

    @Test func subscribersSeeLedgerEventsAfterCommit() async throws {
        let f = try await Fixture()
        let stream = f.outbox.subscribe(after: 0)
        let task = try await f.ledger.create(NewTask(agentID: f.agent.id, request: "r"), by: .user)
        _ = try await f.ledger.move(taskID: task.id, to: .running, by: .system)
        var seen: [TaskState] = []
        for try await event in stream {
            seen.append(event.state)
            if seen.count == 2 { break }
        }
        #expect(seen == [.queued, .running])
    }

    @Test func waitingForTheModelIsAnEventNotAStateChange() async throws {
        let f = try await Fixture()
        let task = try await f.ledger.create(NewTask(agentID: f.agent.id, request: "r"), by: .user)
        _ = try await f.ledger.move(taskID: task.id, to: .running, by: .system)
        let waiting = try await f.ledger.note(taskID: task.id, event: .waiting, reason: .modelSlot)
        let resumed = try await f.ledger.note(taskID: task.id, event: .resumed, reason: nil)

        #expect(waiting.state == .running)
        #expect(waiting.reason == .modelSlot)
        #expect(resumed.sequence == waiting.sequence + 1)
        #expect(try await f.tasks.task(id: task.id)?.state == .running)
        // Notes are status only: the audit trail records state changes.
        #expect(try await f.auditEntries().count == 2)
    }

    @Test func recoveryInterruptsRunningTasksAndKeepsQueuedOnes() async throws {
        let f = try await Fixture()
        let running = try await f.ledger.create(NewTask(agentID: f.agent.id, request: "r"), by: .user)
        let waiting = try await f.ledger.create(NewTask(agentID: f.agent.id, request: "w"), by: .user)
        let queued = try await f.ledger.create(NewTask(agentID: f.agent.id, request: "q"), by: .user)
        _ = try await f.ledger.move(taskID: running.id, to: .running, by: .system)
        _ = try await f.ledger.move(taskID: waiting.id, to: .running, by: .system)
        _ = try await f.ledger.move(taskID: waiting.id, to: .waiting, by: .system)
        let before = try await f.outbox.latestSequence()

        #expect(try await f.ledger.recoverInterrupted() == [running.id])

        let events = try await f.outbox.events(after: before, limit: 10)
        #expect(events.map(\.taskID) == [running.id])
        #expect(events.map(\.event) == [.interrupted])
        #expect(events.map(\.state) == [.failed])
        let entry = try #require(try await f.auditEntries().last)
        #expect(entry.action == .runFinished)
        #expect(entry.outcome == .error)
        #expect(entry.actor == .system)
        // Track A (BUG-06): the failure says why, as a code.
        #expect(entry.detail.values["reason"] == .string("interrupted"))
        #expect(try await f.tasks.task(id: waiting.id)?.state == .waiting)
        // D-112: a queued task never started, so a relaunch keeps it queued.
        #expect(try await f.tasks.task(id: queued.id)?.state == .queued)
        #expect(try await f.tasks.nextQueued()?.id == queued.id)
        #expect(try await f.ledger.recoverInterrupted().isEmpty)
        #expect(try await f.audit.verify().isIntact)
    }

    // D-017: quit marks a task exactly as launch recovery would.
    @Test func interruptingARunningTaskFailsItWithItsEventAndAuditEntry() async throws {
        let f = try await Fixture()
        let task = try await f.ledger.create(NewTask(agentID: f.agent.id, request: "secret plan"), by: .user)
        _ = try await f.ledger.move(taskID: task.id, to: .running, by: .system)
        _ = try await f.tasks.appendStep(taskID: task.id, NewTaskStep(kind: .note, content: "kept"))

        let stopped = try await f.ledger.interrupt(taskID: task.id)
        #expect(stopped.state == .failed)
        #expect(stopped.failureReason == interruptedTaskReason)
        #expect(stopped.finishedAt != nil)
        let events = try await f.outbox.events(after: 0, limit: 10)
        #expect(events.last?.event == .interrupted && events.last?.state == .failed)
        let last = try #require(try await f.auditEntries().last)
        #expect(last.action == .runFinished && last.outcome == .error && last.actor == .system)
        #expect(
            last.detail.values == [
                "from": .string("running"), "to": .string("failed"), "reason": .string("interrupted"),
            ]
        )
        #expect(try await f.tasks.detail(id: task.id)?.steps.map(\.content) == ["kept"])
        #expect(try await f.audit.verify().isIntact)

        // Already settled: a second interrupt changes nothing and says so.
        await #expect(throws: TaskStoreError.self) { try await f.ledger.interrupt(taskID: task.id) }
        #expect(try await f.outbox.events(after: 0, limit: 10).count == events.count)
    }

    @Test func aWaitingTaskIsNotInterrupted() async throws {
        let f = try await Fixture()
        let task = try await f.ledger.create(NewTask(agentID: f.agent.id, request: "r"), by: .user)
        _ = try await f.ledger.move(taskID: task.id, to: .running, by: .system)
        _ = try await f.ledger.move(taskID: task.id, to: .waiting, by: .system)
        await #expect(throws: TaskStoreError.illegalTransition(taskID: task.id, from: .waiting, to: .failed))
        {
            try await f.ledger.interrupt(taskID: task.id)
        }
        #expect(try await f.tasks.task(id: task.id)?.state == .waiting)
        await #expect(throws: TaskStoreError.taskNotFound(f.agent.id)) {
            try await f.ledger.interrupt(taskID: f.agent.id)
        }
    }
}
