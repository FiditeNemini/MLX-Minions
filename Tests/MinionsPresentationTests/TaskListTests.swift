import Foundation
import MinionsCore
import Testing

@testable import MinionsPresentation

// p6-shell: the task list the shell and the Tasks page show, kept current by content-free status
// events (OB-001), its filters (D-013: a task list with status filters) and the toolbar summary.

private let agent = UUID()

private func task(_ state: TaskState, at seconds: TimeInterval, parent: UUID? = nil) -> TaskRecord {
    let date = Date(timeIntervalSince1970: seconds)
    return TaskRecord(
        id: UUID(),
        agentID: agent,
        request: "r\(Int(seconds))",
        state: state,
        parentID: parent,
        createdAt: date,
        updatedAt: date
    )
}

private func event(_ record: TaskRecord, _ state: TaskState, at seconds: TimeInterval) -> StatusEvent {
    StatusEvent(
        taskID: record.id,
        agentID: record.agentID,
        state: state,
        timestamp: Date(timeIntervalSince1970: seconds)
    )
}

@Suite struct TaskListTests {
    @Test func newestFirst() {
        let a = task(.completed, at: 10)
        let b = task(.queued, at: 30)
        let c = task(.running, at: 20)
        #expect(TaskList([a, b, c]).tasks.map(\.id) == [b.id, c.id, a.id])
    }

    @Test func filtersSplitByWhatTheUserCanDo() {
        let tasks = [
            task(.queued, at: 1), task(.running, at: 2), task(.waiting, at: 3), task(.completed, at: 4),
            task(.failed, at: 5), task(.cancelled, at: 6),
        ]
        let list = TaskList(tasks)
        #expect(list.filtered(.all).count == 6)
        #expect(Set(list.filtered(.active).map(\.state)) == [.queued, .running])
        #expect(list.filtered(.waiting).map(\.state) == [.waiting])
        #expect(Set(list.filtered(.finished).map(\.state)) == [.completed, .failed, .cancelled])
        #expect(list.count(.finished) == 3)
    }

    @Test func subtasksAreHiddenUnlessAskedFor() {
        let parent = task(.waiting, at: 1)
        let child = task(.running, at: 2, parent: parent.id)
        let list = TaskList([parent, child])
        #expect(list.filtered(.all).map(\.id) == [parent.id])
        #expect(list.filtered(.all, includeSubtasks: true).count == 2)
        #expect(list.subtasks(of: parent.id).map(\.id) == [child.id])
    }

    @Test func anEventMovesAKnownTaskAndAsksForAnUnknownOne() {
        let a = task(.queued, at: 1)
        var list = TaskList([a])
        #expect(list.apply(event(a, .running, at: 5)) == .updated)
        #expect(list.tasks.first?.state == .running)
        #expect(list.tasks.first?.updatedAt == Date(timeIntervalSince1970: 5))
        let stranger = task(.queued, at: 9)
        #expect(list.apply(event(stranger, .queued, at: 9)) == .unknownTask)
        #expect(list.tasks.count == 1)
    }

    @Test func anOlderEventNeverRewindsAState() {
        let a = task(.completed, at: 10)
        var list = TaskList([a])
        #expect(list.apply(event(a, .running, at: 5)) == .stale)
        #expect(list.tasks.first?.state == .completed)
    }

    @Test func upsertReplacesByIDAndKeepsTheOrder() {
        let a = task(.queued, at: 1)
        let b = task(.queued, at: 2)
        var list = TaskList([a, b])
        var newer = a
        newer.state = .completed
        newer.finalAnswer = "done"
        list.upsert(newer)
        #expect(list.tasks.map(\.id) == [b.id, a.id])
        #expect(list.task(a.id)?.finalAnswer == "done")
        list.upsert(task(.queued, at: 3))
        #expect(list.tasks.count == 3)
        #expect(list.tasks.first?.request == "r3")
    }

    @Test func theSummaryCountsTopLevelAndSubtasks() {
        let parent = task(.waiting, at: 1)
        let list = TaskList([
            parent, task(.running, at: 2, parent: parent.id), task(.queued, at: 3), task(.queued, at: 4),
            task(.completed, at: 5),
        ])
        #expect(list.summary == QueueSummary(running: 1, queued: 2, waiting: 1))
    }

    @Test func thePillSaysWhatTheModelIsDoing() {
        #expect(QueueSummary().pill(model: "Qwen3.5-4B") == "Qwen3.5-4B · idle")
        #expect(
            QueueSummary(running: 1, queued: 2, waiting: 1).pill(model: "Qwen3.5-4B")
                == "Qwen3.5-4B · 1 running · 2 queued · 1 waiting"
        )
        #expect(QueueSummary(running: 0, queued: 0, waiting: 2).pill(model: "m") == "m · 2 waiting")
        // UAT 24 Nov: a benchmark or tuning run is named, so the model isn't called idle.
        #expect(QueueSummary().pill(model: "m", busyWith: "benchmarking") == "m · benchmarking")
        #expect(QueueSummary(queued: 1).pill(model: "m", busyWith: "tuning") == "m · tuning · 1 queued")
    }

    @Test func filterTitlesAreStable() {
        #expect(TaskFilter.allCases.map(\.title) == ["All", "Active", "Waiting", "Finished"])
    }
}

// UAT 26 Nov: projects on the task list, and deleted tasks leaving it.
@Suite struct TaskListProjectTests {
    @Test func filtersByProjectAndListsNames() {
        var a = task(.completed, at: 10)
        a.project = "news"
        var b = task(.failed, at: 20)
        b.project = "Archive"
        let c = task(.completed, at: 30)
        var list = TaskList([a, b, c])
        #expect(list.projects == ["Archive", "news"])
        #expect(list.filtered(.all, project: .named("news")).map(\.id) == [a.id])
        #expect(list.filtered(.all, project: .none).map(\.id) == [c.id])
        #expect(list.filtered(.all, project: .any).count == 3)
        list.remove([a.id, c.id])
        #expect(list.tasks.map(\.id) == [b.id])
    }
}
