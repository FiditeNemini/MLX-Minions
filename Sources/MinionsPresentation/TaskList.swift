import Foundation
import MinionsCore

/// The task-list filters (D-013: the shell's task list with status filters).
public enum TaskFilter: String, CaseIterable, Identifiable, Sendable {
    case all, active, waiting, finished

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: "All"
        case .active: "Active"
        case .waiting: "Waiting"
        case .finished: "Finished"
        }
    }

    public func matches(_ state: TaskState) -> Bool {
        switch self {
        case .all: true
        case .active: state == .queued || state == .running
        case .waiting: state == .waiting
        case .finished: state.isTerminal
        }
    }
}

/// UAT 26 Nov: which project's tasks the list shows.
public enum ProjectFilter: Hashable, Sendable {
    case any
    /// Tasks filed under no project.
    case none
    case named(String)

    public func matches(_ project: String?) -> Bool {
        switch self {
        case .any: true
        case .none: project == nil
        case .named(let name): project == name
        }
    }
}

/// What the queue is doing, for the toolbar's model pill. Subtasks count too: they use the model.
public struct QueueSummary: Equatable, Sendable {
    public var running: Int
    public var queued: Int
    public var waiting: Int

    public init(running: Int = 0, queued: Int = 0, waiting: Int = 0) {
        self.running = running
        self.queued = queued
        self.waiting = waiting
    }

    /// `busyWith` names work that holds the model outside the queue ("benchmarking", "tuning").
    public func pill(model: String, busyWith: String? = nil) -> String {
        var parts = [model]
        if let busyWith { parts.append(busyWith) }
        if running > 0 { parts.append("\(running) running") }
        if queued > 0 { parts.append("\(queued) queued") }
        if waiting > 0 { parts.append("\(waiting) waiting") }
        if parts.count == 1 { parts.append("idle") }
        return parts.joined(separator: " · ")
    }
}

/// The tasks the app knows about, newest first, kept current by status events. An event carries
/// no content (OB-001), so it only moves a known task's state; a task the list hasn't seen is
/// reported so the caller reads it from the store.
public struct TaskList: Equatable, Sendable {
    public enum EventOutcome: Equatable, Sendable {
        case updated
        /// Older than what the list already has: ignored (events can be delivered late).
        case stale
        case unknownTask
    }

    public private(set) var tasks: [TaskRecord]

    public init(_ tasks: [TaskRecord] = []) {
        self.tasks = tasks.sorted(by: Self.newestFirst)
    }

    public func task(_ id: UUID) -> TaskRecord? { tasks.first { $0.id == id } }

    public func filtered(_ filter: TaskFilter, includeSubtasks: Bool = false) -> [TaskRecord] {
        tasks.filter { (includeSubtasks || $0.parentID == nil) && filter.matches($0.state) }
    }

    public func count(_ filter: TaskFilter) -> Int { filtered(filter).count }

    /// UAT 26 Nov: the project names in use, sorted case-insensitively.
    public var projects: [String] {
        Set(tasks.compactMap(\.project)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// `filtered(_:)` narrowed to one project (nil: every task).
    public func filtered(_ filter: TaskFilter, project: ProjectFilter) -> [TaskRecord] {
        filtered(filter).filter { project.matches($0.project) }
    }

    /// Drops tasks the store deleted (and their subtasks' links stay as they are).
    public mutating func remove(_ ids: Set<UUID>) {
        tasks.removeAll { ids.contains($0.id) }
    }

    public func subtasks(of parentID: UUID) -> [TaskRecord] {
        tasks.filter { $0.parentID == parentID }.reversed()
    }

    public var summary: QueueSummary {
        tasks.reduce(into: QueueSummary()) { summary, task in
            switch task.state {
            case .running: summary.running += 1
            case .queued: summary.queued += 1
            case .waiting: summary.waiting += 1
            default: break
            }
        }
    }

    public mutating func replace(_ all: [TaskRecord]) {
        tasks = all.sorted(by: Self.newestFirst)
    }

    /// Adds a task or replaces the one with its id (a fresh read from the store wins).
    public mutating func upsert(_ record: TaskRecord) {
        if let index = tasks.firstIndex(where: { $0.id == record.id }) {
            tasks[index] = record
        } else {
            tasks.append(record)
            tasks.sort(by: Self.newestFirst)
        }
    }

    @discardableResult
    public mutating func apply(_ event: StatusEvent) -> EventOutcome {
        guard let index = tasks.firstIndex(where: { $0.id == event.taskID }) else { return .unknownTask }
        guard event.timestamp >= tasks[index].updatedAt else { return .stale }
        tasks[index].state = event.state
        tasks[index].updatedAt = event.timestamp
        return .updated
    }

    /// Creation order: a task keeps its place while it changes state.
    private static func newestFirst(_ a: TaskRecord, _ b: TaskRecord) -> Bool {
        a.createdAt != b.createdAt ? a.createdAt > b.createdAt : a.id.uuidString > b.id.uuidString
    }
}
