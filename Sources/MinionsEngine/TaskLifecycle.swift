import Foundation
import MinionsCore

/// The one way the controller changes a task's state (RT-011). Each call is atomic: the task row,
/// its content-free status event (OB-001) and its audit entry (ST-007) commit together or not at
/// all, so the observer and the audit trail can never disagree with the store.
public protocol TaskLifecycle: Sendable {
    /// Creates a queued task; audited as created, or as delegated when it has a parent.
    func create(_ new: NewTask, by actor: AuditActor) async throws -> TaskRecord

    /// Moves a task through a legal transition. `reason` is recorded on the status event when the
    /// new state is `waiting`; the texts are stored on the task only, never in events or the audit.
    func move(
        taskID: UUID,
        to state: TaskState,
        reason: WaitReason?,
        failureReason: String?,
        finalAnswer: String?,
        by actor: AuditActor
    ) async throws -> TaskRecord

    /// Emits a status event without changing state: a tool call, or a running task waiting for
    /// (`.waiting` with `.modelSlot`) and then getting (`.resumed`) the single model slot.
    @discardableResult
    func note(taskID: UUID, event: StatusEventKind, reason: WaitReason?) async throws -> StatusEvent

    /// Marks one running or queued task as interrupted: `failed` with `interruptedTaskReason`, an
    /// `.interrupted` status event and an audit entry, as launch recovery does (D-017). Its steps
    /// and messages are kept. Throws `illegalTransition` for a task in any other state.
    func interrupt(taskID: UUID) async throws -> TaskRecord

    /// Launch-time recovery: running tasks become failed ("interrupted"), each with its status event
    /// and audit entry. Nothing that ran is requeued (ST-009); a queued task never started, so it
    /// stays queued (D-112). Returns the recovered ids.
    func recoverInterrupted() async throws -> [UUID]
}

extension TaskLifecycle {
    public func move(taskID: UUID, to state: TaskState, by actor: AuditActor) async throws -> TaskRecord {
        try await move(
            taskID: taskID,
            to: state,
            reason: state == .waiting ? .user : nil,
            failureReason: nil,
            finalAnswer: nil,
            by: actor
        )
    }
}
