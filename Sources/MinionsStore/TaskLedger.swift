import Foundation
import GRDB
import MinionsCore
import MinionsEngine

/// `TaskLifecycle` on the app's database: a task change, its status event and its audit entry in
/// one write transaction (the transactional-outbox pattern). Subscribers of `outbox` are woken
/// only after the commit; a failure anywhere rolls all three back.
///
/// Status events and audit entries carry ids, states and counts only. The request, the failure
/// reason and the final answer stay on the task row.
public struct TaskLedger: TaskLifecycle {
    private let database: MinionsDatabase
    private let outbox: GRDBStatusOutbox
    private let now: @Sendable () -> Date

    /// Pass the database's one `GRDBStatusOutbox`: its live subscribers are the ones woken.
    public init(
        database: MinionsDatabase,
        outbox: GRDBStatusOutbox,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.database = database
        self.outbox = outbox
        self.now = now
    }

    public func create(_ new: NewTask, by actor: AuditActor) async throws -> TaskRecord {
        let stamp = now()
        let outbox = outbox
        return try await database.writer.write { db in
            let task = try GRDBTaskStore.createTask(db, new, at: stamp)
            let continued = new.continuesTaskID != nil
            try Self.publish(
                task,
                event: continued ? .followUp : .queued,
                reason: nil,
                at: stamp,
                to: outbox,
                in: db
            )
            // A follow-up records which task it continues and how much it carried: ids and counts.
            var extra: [String: AuditValue] = [:]
            if let earlier = new.continuesTaskID {
                extra["continues"] = .string(earlier.uuidString)
                extra["carried"] = .int(Int64(new.history.count))
            }
            try Self.audit(
                task,
                action: continued ? .taskContinued : (new.parentID == nil ? .taskCreated : .taskDelegated),
                from: nil,
                actor: actor,
                at: stamp,
                extra: extra,
                in: db
            )
            return task
        }
    }

    public func move(
        taskID: UUID,
        to state: TaskState,
        reason: WaitReason?,
        failureReason: String?,
        finalAnswer: String?,
        by actor: AuditActor
    ) async throws -> TaskRecord {
        let stamp = now()
        let outbox = outbox
        return try await database.writer.write { db in
            guard let before = try GRDBTaskStore.fetchTask(db, id: taskID) else {
                throw TaskStoreError.taskNotFound(taskID)
            }
            let task = try GRDBTaskStore.transition(
                db,
                taskID: taskID,
                to: state,
                failureReason: failureReason,
                finalAnswer: finalAnswer,
                at: stamp
            )
            try Self.publish(
                task,
                event: nil,
                reason: state == .waiting ? (reason ?? .user) : nil,
                at: stamp,
                to: outbox,
                in: db
            )
            try Self.audit(
                task,
                action: Self.action(for: state),
                from: before.state,
                actor: actor,
                at: stamp,
                in: db
            )
            return task
        }
    }

    @discardableResult
    public func note(taskID: UUID, event: StatusEventKind, reason: WaitReason?) async throws -> StatusEvent {
        let stamp = now()
        let outbox = outbox
        return try await database.writer.write { db in
            guard let task = try GRDBTaskStore.fetchTask(db, id: taskID) else {
                throw TaskStoreError.taskNotFound(taskID)
            }
            return try Self.publish(task, event: event, reason: reason, at: stamp, to: outbox, in: db)
        }
    }

    public func recoverInterrupted() async throws -> [UUID] {
        let stamp = now()
        let outbox = outbox
        return try await database.writer.write { db in
            let ids = try String.fetchAll(
                db,
                sql: "SELECT id FROM tasks WHERE state = 'running' ORDER BY rowid"
            ).compactMap { UUID(uuidString: $0) }
            for id in ids {
                guard let before = try GRDBTaskStore.fetchTask(db, id: id) else { continue }
                _ = try Self.interrupt(before, at: stamp, to: outbox, in: db)
            }
            return ids
        }
    }

    public func interrupt(taskID: UUID) async throws -> TaskRecord {
        let stamp = now()
        let outbox = outbox
        return try await database.writer.write { db in
            guard let before = try GRDBTaskStore.fetchTask(db, id: taskID) else {
                throw TaskStoreError.taskNotFound(taskID)
            }
            // A waiting task holds no live work, so quitting leaves it waiting.
            guard before.state == .running || before.state == .queued else {
                throw TaskStoreError.illegalTransition(taskID: taskID, from: before.state, to: .failed)
            }
            return try Self.interrupt(before, at: stamp, to: outbox, in: db)
        }
    }

    private static func interrupt(
        _ before: TaskRecord,
        at stamp: Date,
        to outbox: GRDBStatusOutbox,
        in db: Database
    ) throws -> TaskRecord {
        let task = try GRDBTaskStore.transition(
            db,
            taskID: before.id,
            to: .failed,
            failureReason: interruptedTaskReason,
            at: stamp
        )
        try publish(task, event: .interrupted, reason: nil, at: stamp, to: outbox, in: db)
        try audit(
            task,
            action: .runFinished,
            outcome: .error,
            from: before.state,
            actor: .system,
            at: stamp,
            in: db
        )
        return task
    }

    // MARK: One transaction's parts

    @discardableResult
    private static func publish(
        _ task: TaskRecord,
        event: StatusEventKind?,
        reason: WaitReason?,
        at stamp: Date,
        to outbox: GRDBStatusOutbox,
        in db: Database
    ) throws -> StatusEvent {
        let stored = try GRDBStatusOutbox.enqueue(
            StatusEvent(
                taskID: task.id,
                agentID: task.agentID,
                parentID: task.parentID,
                event: event,
                state: task.state,
                reason: reason,
                timestamp: stamp,
                toolCalls: task.usage.toolCalls,
                tokens: task.usage.tokens
            ),
            in: db,
            publishingTo: outbox
        )
        try GRDBStatusOutbox.prune(outbox.retention, in: db)
        return stored
    }

    private static func audit(
        _ task: TaskRecord,
        action: AuditAction,
        outcome: AuditOutcome? = nil,
        from: TaskState?,
        actor: AuditActor,
        at stamp: Date,
        extra: [String: AuditValue] = [:],
        in db: Database
    ) throws {
        // States, ids and counts only: never the request, the answer or the failure text.
        var values = extra
        values["to"] = .string(task.state.rawValue)
        if let from { values["from"] = .string(from.rawValue) }
        // Track A (BUG-06): a failure says why, as a fixed code (never the failure text).
        if task.state == .failed {
            values["reason"] = .string(FailureCode.classify(task.failureReason).rawValue)
        }
        _ = try GRDBAuditLog.append(
            AuditDraft(
                actor: actor,
                action: action,
                outcome: outcome ?? (task.state == .failed ? .error : .ok),
                taskID: task.id,
                detail: try AuditDetail(values)
            ),
            at: stamp,
            in: db
        )
    }

    private static func action(for state: TaskState) -> AuditAction {
        switch state {
        case .running: .runStarted
        case .completed, .failed: .runFinished
        case .cancelled: .taskCancelled
        case .queued, .waiting: .taskMoved
        }
    }
}
