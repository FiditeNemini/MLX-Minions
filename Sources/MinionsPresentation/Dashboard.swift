import Foundation
import MinionsCore

/// The Dashboard's task widgets (OB-004): what waits on the user, what is running or queued,
/// what finished lately and today. Top-level tasks only; subtasks show inside their parent.
public struct Dashboard: Equatable, Sendable {
    public struct Today: Equatable, Sendable {
        public var completed: Int
        public var failed: Int
    }

    public static let recentCount = 5

    public let waiting: [TaskRecord]
    public let active: [TaskRecord]
    public let recent: [TaskRecord]
    public let today: Today

    public init(_ list: TaskList, now: Date, calendar: Calendar = .current) {
        let top = list.tasks.filter { $0.parentID == nil }
        waiting = top.filter { $0.state == .waiting }
        active = top.filter { $0.state == .running || $0.state == .queued }
        let finished = top.filter(\.state.isTerminal).sorted {
            ($0.finishedAt ?? $0.updatedAt) > ($1.finishedAt ?? $1.updatedAt)
        }
        recent = Array(finished.prefix(Self.recentCount))
        let midnight = calendar.startOfDay(for: now)
        let todays = finished.filter { ($0.finishedAt ?? $0.updatedAt) >= midnight }
        today = Today(
            completed: todays.filter { $0.state == .completed }.count,
            failed: todays.filter { $0.state == .failed }.count
        )
    }
}
