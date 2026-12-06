import Foundation

// UAT 30 Nov: what a running turn has written so far, for an open thread to show as it streams.
// In memory only: never the store, status events (OB-001 stays content-free), the audit or the
// observer. The stored step is still written once when the turn ends; `end` clears the live view.
// Broadcasts are throttled (`interval`), and the latest state is always delivered.

/// A turn in progress: reasoning and visible text so far.
public struct LiveTurn: Equatable, Sendable {
    public var reasoning: String
    public var text: String

    public init(reasoning: String = "", text: String = "") {
        self.reasoning = reasoning
        self.text = text
    }
}

public actor LiveTurns {
    private let interval: Duration
    private var turns: [UUID: LiveTurn] = [:]
    private var lastSent: [UUID: ContinuousClock.Instant] = [:]
    private var sent: [UUID: Int] = [:]
    private var flushes: [UUID: Task<Void, Never>] = [:]
    private var subscribers: [UUID: [UUID: AsyncStream<LiveTurn?>.Continuation]] = [:]

    /// About eight screen updates a second by default: smooth, and nothing next to generation.
    public init(interval: Duration = .milliseconds(120)) {
        self.interval = interval
    }

    /// The task's live turn as it changes: the current state first (if any), nil when a turn ends.
    public func updates(for task: UUID) -> AsyncStream<LiveTurn?> {
        let (stream, continuation) = AsyncStream<LiveTurn?>.makeStream(bufferingPolicy: .bufferingNewest(8))
        let id = UUID()
        subscribers[task, default: [:]][id] = continuation
        if let turn = turns[task] { continuation.yield(turn) }
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(task, id) }
        }
        return stream
    }

    public func append(_ task: UUID, reasoning: String = "", text: String = "") {
        var turn = turns[task] ?? LiveTurn()
        turn.reasoning += reasoning
        turn.text += text
        turns[task] = turn
        let now = ContinuousClock.now
        if let last = lastSent[task], now - last < interval {
            guard flushes[task] == nil else { return }
            let wait = interval - (now - last)
            flushes[task] = Task { [weak self] in
                try? await Task.sleep(for: wait)
                await self?.flush(task)
            }
            return
        }
        broadcast(task)
    }

    /// The turn ended: its step is being stored; the live view clears.
    public func end(_ task: UUID) {
        flushes.removeValue(forKey: task)?.cancel()
        turns[task] = nil
        lastSent[task] = nil
        sent[task] = nil
        for continuation in subscribers[task]?.values ?? [:].values { continuation.yield(nil) }
    }

    public func current(_ task: UUID) -> LiveTurn? { turns[task] }

    /// How many updates went out for the task's current turn (for tests).
    public func broadcasts(_ task: UUID) -> Int { sent[task] ?? 0 }

    private func flush(_ task: UUID) {
        flushes[task] = nil
        guard turns[task] != nil, !Task.isCancelled else { return }
        broadcast(task)
    }

    private func broadcast(_ task: UUID) {
        guard let turn = turns[task] else { return }
        lastSent[task] = .now
        sent[task, default: 0] += 1
        for continuation in subscribers[task]?.values ?? [:].values { continuation.yield(turn) }
    }

    private func unsubscribe(_ task: UUID, _ id: UUID) {
        subscribers[task]?[id] = nil
        if subscribers[task]?.isEmpty == true { subscribers[task] = nil }
    }
}
