import Synchronization

/// A first-come, first-served gate for up to `limit` jobs at once (1 by default: one generation
/// at a time). Callers past the limit queue here instead of contending for the GPU. A caller
/// cancelled while waiting leaves the queue at once with `CancellationError` and is never handed a
/// slot. Whoever `acquire`s must `release`.
public final class SingleFlight: Sendable {
    private struct State {
        var limit: Int
        var inUse = 0
        var next: UInt64 = 0
        var waiters: [(id: UInt64, continuation: CheckedContinuation<Void, Error>)] = []
    }

    private let state: Mutex<State>

    public init(limit: Int = 1) { state = Mutex(State(limit: max(1, limit))) }

    /// Callers waiting for a slot.
    public var waiting: Int { state.withLock { $0.waiters.count } }
    /// Slots held now.
    public var inUse: Int { state.withLock { $0.inUse } }
    /// Every slot is held: a new caller would wait.
    public var isBusy: Bool { state.withLock { $0.inUse >= $0.limit } }
    public var limit: Int { state.withLock { $0.limit } }

    /// Changes the number of slots. Raising it admits waiters at once; lowering it lets the
    /// holders finish and admits no one until the count is under the new limit.
    public func setLimit(_ limit: Int) {
        let admitted = state.withLock { s -> [CheckedContinuation<Void, Error>] in
            s.limit = max(1, limit)
            return Self.admit(&s)
        }
        for continuation in admitted { continuation.resume() }
    }

    public func acquire() async throws {
        try Task.checkCancellation()
        let id = state.withLock { s in
            s.next += 1
            return s.next
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                // Decide under the lock, resume outside it.
                let now: Result<Void, Error>? = state.withLock { s in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if s.inUse < s.limit, s.waiters.isEmpty {
                        s.inUse += 1
                        return .success(())
                    }
                    s.waiters.append((id, continuation))
                    return nil
                }
                if let now { continuation.resume(with: now) }
            }
        } onCancel: {
            let removed = state.withLock { s in
                s.waiters.firstIndex { $0.id == id }.map { s.waiters.remove(at: $0).continuation }
            }
            removed?.resume(throwing: CancellationError())
        }
    }

    /// Takes a slot only if one is free and nobody waits; never waits. Release it after.
    public func tryAcquire() -> Bool {
        state.withLock { s in
            guard s.inUse < s.limit, s.waiters.isEmpty else { return false }
            s.inUse += 1
            return true
        }
    }

    /// Gives a slot back: to the longest waiter if the limit allows, else frees it.
    public func release() {
        let admitted = state.withLock { s -> [CheckedContinuation<Void, Error>] in
            s.inUse = max(0, s.inUse - 1)
            return Self.admit(&s)
        }
        for continuation in admitted { continuation.resume() }
    }

    private static func admit(_ s: inout State) -> [CheckedContinuation<Void, Error>] {
        var out: [CheckedContinuation<Void, Error>] = []
        while s.inUse < s.limit, !s.waiters.isEmpty {
            s.inUse += 1
            out.append(s.waiters.removeFirst().continuation)
        }
        return out
    }
}
