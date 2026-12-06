import Foundation
import MinionsCore

/// How much of the outbox is kept (OB-001). Minions capped the undelivered backlog at 4096 and
/// dropped newer events; here the in-process stream has no broker to back up, so the *oldest*
/// events are pruned instead and the newest are always kept.
public struct StatusRetention: Sendable, Equatable {
    public var maxEvents: Int
    public var maxAge: TimeInterval?

    public init(maxEvents: Int = 4096, maxAge: TimeInterval? = nil) {
        self.maxEvents = max(1, maxEvents)
        self.maxAge = maxAge
    }
}

/// A durable, ordered log of content-free status events with live subscription.
///
/// Delivery semantics: an event is durable before it is visible to any reader or subscriber, and
/// subscribers only ever see committed events. Sequences are assigned by the store, strictly
/// increasing and gapless (pruned sequences are never reused). Delivery to a subscriber is
/// at-least-once from its own cursor, in order, without duplicates within one subscription.
public protocol StatusOutbox: Sendable {
    /// Stores `event` (its `sequence` is ignored) and returns it with the assigned sequence.
    func enqueue(_ event: StatusEvent) async throws -> StatusEvent

    /// Up to `limit` events (clamped to 1...1000) with sequence greater than `sequence`, ascending.
    func events(after sequence: UInt64, limit: Int) async throws -> [StatusEvent]

    /// The highest sequence ever assigned (0 when none). A subscriber starts "from now" with this.
    func latestSequence() async throws -> UInt64

    /// Replays events after `sequence` then follows new ones, with no gap and no duplicate.
    ///
    /// Each subscription is independent and pull-based: the outbox buffers at most one page for it,
    /// so a slow subscriber never blocks writers or other subscribers and never loses events; it
    /// simply reads later. If retention prunes events the subscriber has not yet read, it resumes
    /// at the oldest retained event (the lost range is observable as a jump in `sequence`). To
    /// resume after a disconnect, subscribe again with the last sequence seen. Cancelling the
    /// consuming task (or dropping the stream) ends it and frees its state. The stream throws
    /// only if the underlying store fails.
    func subscribe(after sequence: UInt64) -> AsyncThrowingStream<StatusEvent, any Error>

    /// Deletes events beyond `retention`; returns how many were removed.
    @discardableResult func prune(_ retention: StatusRetention) async throws -> Int

    /// Deletes every event of a deleted task (Minions' `forget_status`).
    func forget(task: UUID) async throws
}
