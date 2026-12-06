import Foundation
import GRDB
import MinionsCore
import MinionsEngine
import Synchronization

public enum StatusOutboxError: Error, Equatable {
    /// A stored row failed validation (bad UUID, unknown enum value, negative count).
    case corruptRow(sequence: Int64)
}

/// Wakes subscribers when new committed rows exist. A generation counter makes a wake that happens
/// between "read the generation" and "start waiting" impossible to lose.
final class StatusWake: Sendable {
    private struct State {
        var generation: UInt64 = 0
        var next: UInt64 = 0
        var waiters: [UInt64: CheckedContinuation<Void, Error>] = [:]
    }

    private let state = Mutex(State())

    var generation: UInt64 { state.withLock { $0.generation } }

    func signal() {
        let woken = state.withLock { s in
            s.generation &+= 1
            let all = Array(s.waiters.values)
            s.waiters.removeAll()
            return all
        }
        for waiter in woken { waiter.resume() }
    }

    /// Returns once the generation differs from `seen`; throws `CancellationError` if cancelled.
    func wait(after seen: UInt64) async throws {
        let id = state.withLock { s in
            s.next += 1
            return s.next
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let now: Result<Void, Error>? = state.withLock { s in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if s.generation != seen { return .success(()) }
                    s.waiters[id] = continuation
                    return nil
                }
                if let now { continuation.resume(with: now) }
            }
        } onCancel: {
            let removed = state.withLock { $0.waiters.removeValue(forKey: id) }
            removed?.resume(throwing: CancellationError())
        }
    }

    var waiterCount: Int { state.withLock { $0.waiters.count } }
}

/// `StatusOutbox` on the app's SQLite database (OB-001).
///
/// Durable before published: `enqueue` writes the row, and only after that transaction commits are
/// subscribers woken; they read committed rows from the table, so a rolled-back transaction is
/// never seen. To write a task transition and its status event atomically, call
/// `enqueue(_:in:publishingTo:)` inside your own transaction.
///
/// Use one instance per database: the wake-up is in-process and per instance.
public final class GRDBStatusOutbox: StatusOutbox {
    private let database: MinionsDatabase
    private let wake = StatusWake()
    let retention: StatusRetention
    private static let pageSize = 100

    /// `retention` is applied on every `enqueue` (default: keep the newest 4096, as Minions capped).
    public init(database: MinionsDatabase, retention: StatusRetention = StatusRetention()) {
        self.database = database
        self.retention = retention
    }

    /// Subscribers currently parked waiting for new events (for tests and diagnostics).
    var parkedSubscribers: Int { wake.waiterCount }

    // MARK: Transactional-outbox entry point

    /// Inserts `event` inside the caller's transaction and returns it with its sequence. If
    /// `outbox` is given, subscribers are woken only after that transaction commits; a rollback
    /// publishes nothing. Without `outbox`, call `publishCommitted()` yourself after commit.
    @discardableResult
    public static func enqueue(
        _ event: StatusEvent,
        in db: Database,
        publishingTo outbox: GRDBStatusOutbox? = nil
    ) throws -> StatusEvent {
        try db.execute(
            sql: """
                INSERT INTO status_events
                    (task_id, agent_id, parent_id, event, state, reason, tool_calls, tokens, timestamp)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                event.taskID.uuidString, event.agentID.uuidString, event.parentID?.uuidString,
                event.event.rawValue, event.state.rawValue, event.reason?.rawValue,
                max(0, event.toolCalls), max(0, event.tokens), event.timestamp.timeIntervalSince1970,
            ]
        )
        var stored = event
        stored.sequence = UInt64(db.lastInsertedRowID)
        if let wake = outbox?.wake {
            db.afterNextTransaction(onCommit: { _ in wake.signal() })
        }
        return stored
    }

    /// Tells live subscribers to look for rows written via the static `enqueue` (call after commit).
    public func publishCommitted() { wake.signal() }

    // MARK: StatusOutbox

    public func enqueue(_ event: StatusEvent) async throws -> StatusEvent {
        let retention = retention
        let stored = try await database.writer.write { db in
            let stored = try Self.enqueue(event, in: db)
            try Self.prune(retention, in: db)
            return stored
        }
        wake.signal()  // after the commit above
        return stored
    }

    public func events(after sequence: UInt64, limit: Int) async throws -> [StatusEvent] {
        let after = Int64(clamping: sequence)
        let limit = min(max(limit, 1), 1000)
        return try await database.writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT sequence, task_id, agent_id, parent_id, event, state, reason,
                           tool_calls, tokens, timestamp
                    FROM status_events WHERE sequence > ? ORDER BY sequence LIMIT ?
                    """,
                arguments: [after, limit]
            )
            return try rows.map(Self.decode)
        }
    }

    public func latestSequence() async throws -> UInt64 {
        try await database.writer.read { db in
            let seq = try Int64.fetchOne(
                db,
                sql: "SELECT seq FROM sqlite_sequence WHERE name = 'status_events'"
            )
            return UInt64(max(0, seq ?? 0))
        }
    }

    public func subscribe(after sequence: UInt64) -> AsyncThrowingStream<StatusEvent, any Error> {
        // Pull-based: `unfolding` runs in the consumer's task, so cancelling the consumer cancels
        // the wait and nothing is left behind. State is just a cursor and one page.
        let cursor = Mutex(Cursor(after: sequence))
        return AsyncThrowingStream<StatusEvent, any Error>(unfolding: { [self] in
            while true {
                if Task.isCancelled { return nil }
                if let next = cursor.withLock({ $0.pop() }) { return next }
                let seen = wake.generation
                let last = cursor.withLock { $0.after }
                let page = try await events(after: last, limit: Self.pageSize)
                if !page.isEmpty {
                    cursor.withLock { $0.load(page) }
                    continue
                }
                do { try await wake.wait(after: seen) } catch { return nil }
            }
        })
    }

    @discardableResult
    public func prune(_ retention: StatusRetention) async throws -> Int {
        try await database.writer.write { db in try Self.prune(retention, in: db) }
    }

    public func forget(task: UUID) async throws {
        try await database.writer.write { db in
            try db.execute(sql: "DELETE FROM status_events WHERE task_id = ?", arguments: [task.uuidString])
        }
    }

    // MARK: Internals

    private struct Cursor {
        var after: UInt64
        var buffer: [StatusEvent] = []
        var index = 0

        init(after: UInt64) { self.after = after }

        mutating func pop() -> StatusEvent? {
            guard index < buffer.count else { return nil }
            defer { index += 1 }
            return buffer[index]
        }

        mutating func load(_ page: [StatusEvent]) {
            buffer = page
            index = 0
            after = page.last?.sequence ?? after
        }
    }

    @discardableResult
    static func prune(_ retention: StatusRetention, in db: Database) throws -> Int {
        try db.execute(
            sql: """
                DELETE FROM status_events WHERE sequence <=
                    (SELECT sequence FROM status_events ORDER BY sequence DESC LIMIT 1 OFFSET ?)
                """,
            arguments: [retention.maxEvents]
        )
        var removed = db.changesCount
        if let maxAge = retention.maxAge {
            try db.execute(
                sql: "DELETE FROM status_events WHERE timestamp < ?",
                arguments: [Date().addingTimeInterval(-maxAge).timeIntervalSince1970]
            )
            removed += db.changesCount
        }
        return removed
    }

    private static func decode(_ row: Row) throws -> StatusEvent {
        let sequence: Int64 = row["sequence"]
        func uuid(_ column: String) throws -> UUID {
            guard let text: String = row[column], let value = UUID(uuidString: text) else {
                throw StatusOutboxError.corruptRow(sequence: sequence)
            }
            return value
        }
        guard
            sequence > 0,
            let eventText: String = row["event"], let event = StatusEventKind(rawValue: eventText),
            let stateText: String = row["state"], let state = TaskState(rawValue: stateText),
            let toolCalls: Int = row["tool_calls"], toolCalls >= 0,
            let tokens: Int = row["tokens"], tokens >= 0,
            let timestamp: Double = row["timestamp"]
        else { throw StatusOutboxError.corruptRow(sequence: sequence) }
        var reason: WaitReason?
        if let text: String = row["reason"] {
            guard let parsed = WaitReason(rawValue: text) else {
                throw StatusOutboxError.corruptRow(sequence: sequence)
            }
            reason = parsed
        }
        var parent: UUID?
        if (row["parent_id"] as String?) != nil { parent = try uuid("parent_id") }
        var result = StatusEvent(
            sequence: UInt64(sequence),
            taskID: try uuid("task_id"),
            agentID: try uuid("agent_id"),
            parentID: parent,
            event: event,
            state: state,
            reason: reason,
            timestamp: Date(timeIntervalSince1970: timestamp),
            toolCalls: toolCalls,
            tokens: tokens
        )
        result.sequence = UInt64(sequence)
        return result
    }
}
