import Foundation
import Synchronization

/// Pause All Agents (safety monitor, D-065). One switch for the whole process, shared by the agent
/// loop, the queue and the scheduler. While it is on:
/// - a model turn that is already generating finishes, but none of the tool calls it asks for runs
///   until Resume (the loop waits before each call);
/// - queued tasks stay queued (the queue starts nothing new);
/// - schedules that come due are skipped, not started later (the scheduler records why).
/// Cancelling or quitting still works while paused: a held task is cancelled as usual.
/// The switch itself changes nothing in the store; `TaskQueue.pauseAll`/`resumeAll` audit it, and
/// `TaskQueue.restorePause` turns it back on at launch from that audit trail (BUG-01, D-111).
public final class PauseGate: Sendable {
    private struct State {
        var paused = false
        var since: Date?
        var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    }
    private let state = Mutex(State())

    public init() {}

    public var isPaused: Bool { state.withLock { $0.paused } }

    /// When the current pause began (nil while running).
    public var pausedSince: Date? { state.withLock { $0.since } }

    /// Tasks waiting at the gate now.
    public var heldCount: Int { state.withLock { $0.waiters.count } }

    /// Returns false when already paused.
    @discardableResult
    public func pause(at date: Date = Date()) -> Bool {
        state.withLock { state in
            guard !state.paused else { return false }
            state.paused = true
            state.since = date
            return true
        }
    }

    /// Releases every held task. Returns false when not paused.
    @discardableResult
    public func resume() -> Bool {
        let released: [CheckedContinuation<Void, Never>]? = state.withLock { state in
            guard state.paused else { return nil }
            state.paused = false
            state.since = nil
            let waiting = Array(state.waiters.values)
            state.waiters = [:]
            return waiting
        }
        guard let released else { return false }
        for waiter in released { waiter.resume() }
        return true
    }

    /// Returns at once when not paused; otherwise waits for `resume()`. Throws `CancellationError`
    /// when the calling task is cancelled, before or while it waits.
    public func waitWhilePaused() async throws {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                // Checked under the lock the cancel handler also takes, so a cancel either finds
                // this waiter registered or this check sees the cancel: never a lost wake-up.
                let waits = state.withLock { state in
                    guard state.paused, !Task.isCancelled else { return false }
                    state.waiters[id] = continuation
                    return true
                }
                if !waits { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.waiters.removeValue(forKey: id) }?.resume()
        }
        try Task.checkCancellation()
    }
}
