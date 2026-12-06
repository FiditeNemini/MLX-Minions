import Foundation
import MinionsCore
import Testing

@testable import MinionsPresentation

// p6-dashboard (OB-004): what needs the user, what is running, what finished lately.

private func task(_ state: TaskState, at seconds: TimeInterval, parent: UUID? = nil) -> TaskRecord {
    let date = Date(timeIntervalSince1970: seconds)
    return TaskRecord(
        id: UUID(),
        agentID: UUID(),
        request: "r\(Int(seconds))",
        state: state,
        parentID: parent,
        createdAt: date,
        updatedAt: date,
        finishedAt: state.isTerminal ? date : nil
    )
}

@Suite struct DashboardTests {
    @Test func needsYouListsTopLevelWaitingAndReviewableTasksFirst() {
        let parent = task(.waiting, at: 5)
        let list = TaskList([
            task(.completed, at: 1), parent, task(.waiting, at: 6, parent: parent.id), task(.running, at: 7),
            task(.waiting, at: 8),
        ])
        let dashboard = Dashboard(list, now: Date(timeIntervalSince1970: 100))
        #expect(dashboard.waiting.map(\.request) == ["r8", "r5"])
        #expect(dashboard.active.map(\.request) == ["r7"])
    }

    @Test func recentIsTheLatestFinishedTopLevelTasks() {
        let tasks =
            (1...8).map { task(.completed, at: TimeInterval($0)) } + [
                task(.failed, at: 9), task(.running, at: 10),
            ]
        let dashboard = Dashboard(TaskList(tasks), now: Date(timeIntervalSince1970: 100))
        #expect(dashboard.recent.map(\.request) == ["r9", "r8", "r7", "r6", "r5"])
    }

    @Test func todayCountsFinishedSinceMidnight() {
        let calendar = Calendar(identifier: .gregorian)
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 15))!
        let morning = now.addingTimeInterval(-3 * 3600).timeIntervalSince1970
        let yesterday = now.addingTimeInterval(-20 * 3600).timeIntervalSince1970
        let list = TaskList([
            task(.completed, at: morning), task(.failed, at: morning + 1), task(.completed, at: yesterday),
        ])
        let dashboard = Dashboard(list, now: now, calendar: calendar)
        #expect(dashboard.today == Dashboard.Today(completed: 1, failed: 1))
    }

    @Test func emptyIsQuiet() {
        let dashboard = Dashboard(TaskList(), now: .now)
        #expect(dashboard.waiting.isEmpty && dashboard.recent.isEmpty && dashboard.active.isEmpty)
        #expect(dashboard.today == Dashboard.Today(completed: 0, failed: 0))
    }
}
