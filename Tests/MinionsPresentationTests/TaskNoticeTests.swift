import Foundation
import MinionsCore
import Testing

@testable import MinionsPresentation

// p8-notifications (OB-005): which status events become a notification, and what it says.
@Suite struct TaskNoticeTests {
    func record(_ state: TaskState, parent: UUID? = nil, failure: String? = nil) -> TaskRecord {
        TaskRecord(
            id: UUID(),
            agentID: UUID(),
            request: "Summarise the README\nplease",
            state: state,
            parentID: parent,
            createdAt: Date(),
            updatedAt: Date(),
            failureReason: failure
        )
    }

    func event(_ kind: StatusEventKind, _ task: TaskRecord, reason: WaitReason? = nil) -> StatusEvent {
        StatusEvent(
            sequence: 1,
            taskID: task.id,
            agentID: task.agentID,
            parentID: task.parentID,
            event: kind,
            state: task.state,
            reason: reason,
            timestamp: Date(),
            toolCalls: 0,
            tokens: 0
        )
    }

    @Test func aQuestionAndTheEndOfATaskAreNotices() throws {
        let waiting = record(.waiting)
        let question = try #require(TaskNotice.make(event(.question, waiting), task: waiting, agent: "Scout"))
        #expect(question.title == "Scout needs your answer")
        #expect(question.body == "Summarise the README")
        let done = record(.completed)
        #expect(
            TaskNotice.make(event(.finished, done), task: done, agent: "Scout")?.title == "Scout finished"
        )
        let failed = record(.failed, failure: "budget: step limit reached")
        let notice = try #require(TaskNotice.make(event(.finished, failed), task: failed, agent: "Scout"))
        #expect(notice.title == "Scout's task failed")
        #expect(notice.body == "Summarise the README — budget: step limit reached")
    }

    @Test func subtasksProgressAndCancellationsAreQuiet() {
        let sub = record(.completed, parent: UUID())
        #expect(TaskNotice.make(event(.finished, sub), task: sub, agent: "Scout") == nil)
        let running = record(.running)
        #expect(TaskNotice.make(event(.tool, running), task: running, agent: "Scout") == nil)
        let cancelled = record(.cancelled)
        #expect(TaskNotice.make(event(.finished, cancelled), task: cancelled, agent: "Scout") == nil)
        // Waiting for the model slot is not waiting for the user.
        let queued = record(.running)
        #expect(
            TaskNotice.make(event(.waiting, queued, reason: .modelSlot), task: queued, agent: "Scout") == nil
        )
    }
}
