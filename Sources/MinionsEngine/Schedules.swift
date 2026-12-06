import Foundation
import MinionsCore

// p8-schedules (RT-020): a schedule starts a task from a template at set times. The task goes
// through the queue like one the user starts (grants checked, the web switch respected). A time
// that passed while the app wasn't running is skipped, never caught up (ST-009: no automatic
// replay); the schedule says so and moves to its next time.

/// When a schedule runs. Weekdays are Calendar weekdays (Sunday = 1 … Saturday = 7).
public enum Cadence: Codable, Hashable, Sendable {
    case once(Date)
    case daily(hour: Int, minute: Int)
    case weekly(weekdays: Set<Int>, hour: Int, minute: Int)
    case everyHours(Int)

    public var problem: String? {
        switch self {
        case .once: nil
        case .daily(let h, let m): Self.timeProblem(h, m)
        case .weekly(let days, let h, let m):
            days.isEmpty || !days.allSatisfy((1...7).contains)
                ? "Choose at least one day." : Self.timeProblem(h, m)
        case .everyHours(let n): (1...168).contains(n) ? nil : "Every 1 to 168 hours."
        }
    }

    static func timeProblem(_ h: Int, _ m: Int) -> String? {
        (0...23).contains(h) && (0...59).contains(m) ? nil : "Choose a time of day."
    }

    /// The first time strictly after `date`; nil when there is none (a past `.once`).
    public func next(after date: Date, calendar: Calendar) -> Date? {
        switch self {
        case .once(let at):
            return at > date ? at : nil
        case .daily(let h, let m):
            return calendar.nextDate(
                after: date,
                matching: DateComponents(hour: h, minute: m, second: 0),
                matchingPolicy: .nextTime
            )
        case .weekly(let days, let h, let m):
            return days.compactMap {
                calendar.nextDate(
                    after: date,
                    matching: DateComponents(hour: h, minute: m, second: 0, weekday: $0),
                    matchingPolicy: .nextTime
                )
            }.min()
        case .everyHours(let n):
            return date.addingTimeInterval(TimeInterval(n * 3600))
        }
    }

    public var summary: String {
        func time(_ h: Int, _ m: Int) -> String { String(format: "%02d:%02d", h, m) }
        switch self {
        case .once(let at): return "Once, \(at.formatted(date: .abbreviated, time: .shortened))"
        case .daily(let h, let m): return "Every day at \(time(h, m))"
        case .weekly(let days, let h, let m):
            let names = Calendar.current.shortWeekdaySymbols
            return days.sorted().map { names[$0 - 1] }.joined(separator: ", ") + " at \(time(h, m))"
        case .everyHours(let n): return n == 1 ? "Every hour" : "Every \(n) hours"
        }
    }
}

public struct Schedule: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var templateID: UUID
    public var cadence: Cadence
    public var enabled: Bool
    public var nextRun: Date?
    public var lastRun: Date?
    /// What happened last time (or why it was skipped). No task content.
    public var lastOutcome: String?
    public var lastTaskID: UUID?

    public init(
        id: UUID = UUID(),
        name: String,
        templateID: UUID,
        cadence: Cadence,
        enabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.templateID = templateID
        self.cadence = cadence
        self.enabled = enabled
    }

    public var problems: [String] {
        var out: [String] = []
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            out.append("Give the schedule a name.")
        }
        if let problem = cadence.problem { out.append(problem) }
        return out
    }
}

public protocol ScheduleStore: Sendable {
    /// By next run (soonest first), then disabled ones by name.
    func schedules() async throws -> [Schedule]
    /// Validates, recomputes the next run from `now` (nil when disabled), stores and returns it.
    func save(_ schedule: Schedule, now: Date, calendar: Calendar) async throws -> Schedule
    /// Stores as is (the scheduler's bookkeeping).
    func put(_ schedule: Schedule) async throws
    func delete(id: UUID) async throws
}

/// Starts due schedules. The app calls `tick()` every half minute.
public struct Scheduler: Sendable {
    /// A run this late (the app was asleep or busy) still starts; later than this it is missed.
    public static let grace: TimeInterval = 10 * 60

    public typealias Submit = @Sendable (NewTask) async throws -> TaskRecord

    let stores: EngineStores
    let calendar: Calendar
    let now: @Sendable () -> Date
    let submit: Submit
    /// D-065: true while all agents are paused; a run that comes due then is skipped, not started.
    let held: @Sendable () -> Bool

    public init(
        stores: EngineStores,
        calendar: Calendar = .current,
        now: @escaping @Sendable () -> Date = { Date() },
        held: @escaping @Sendable () -> Bool = { false },
        submit: @escaping Submit
    ) {
        self.held = held
        self.stores = stores
        self.calendar = calendar
        self.now = now
        self.submit = submit
    }

    /// Starts what is due; returns the tasks started.
    @discardableResult
    public func tick() async throws -> [TaskRecord] {
        let stamp = now()
        var started: [TaskRecord] = []
        for var schedule in try await stores.schedules.schedules() where schedule.enabled {
            guard let due = schedule.nextRun, due <= stamp else { continue }
            schedule.nextRun = schedule.cadence.next(after: stamp, calendar: calendar)
            if stamp.timeIntervalSince(due) > Self.grace {
                schedule.lastOutcome =
                    "Missed \(due.formatted(date: .abbreviated, time: .shortened)): MLX-Minions wasn't running."
            } else if held() {
                schedule.lastOutcome =
                    "Skipped \(due.formatted(date: .abbreviated, time: .shortened)): all agents were paused."
            } else if let template = try await stores.templates.templates().first(where: {
                $0.id == schedule.templateID
            }) {
                schedule.lastRun = stamp
                do {
                    let task = try await submit(
                        NewTask(
                            agentID: template.agentID,
                            request: template.request,
                            grants: template.grants,
                            workspace: template.workspacePath.map {
                                URL(fileURLWithPath: $0, isDirectory: true)
                            },
                            taskType: template.taskType
                        )
                    )
                    schedule.lastTaskID = task.id
                    schedule.lastOutcome = "Started a task."
                    started.append(task)
                } catch {
                    schedule.lastOutcome =
                        "Not started: "
                        + ((error as? LocalizedError)?.errorDescription ?? String(describing: error))
                }
            } else {
                schedule.enabled = false
                schedule.nextRun = nil
                schedule.lastOutcome = "Paused: its template was deleted."
            }
            if schedule.nextRun == nil { schedule.enabled = false }
            try await stores.schedules.put(schedule)
        }
        return started
    }
}
