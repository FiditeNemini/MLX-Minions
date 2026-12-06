import Foundation
import Synchronization

/// What the delegation tools and the queue share: which running tasks are parked waiting for a
/// subtask (a parked task holds no concurrency slot, so its subtask can always start), and a way
/// to wake the queue when a subtask is created.
public final class TaskCoordinator: Sendable {
    private struct State {
        var parked: Set<UUID> = []
        var wake: (@Sendable () -> Void)?
    }
    private let state = Mutex(State())

    public init() {}

    public var parked: Set<UUID> { state.withLock { $0.parked } }

    /// Set by the queue when it starts.
    public func onWake(_ wake: (@Sendable () -> Void)?) {
        state.withLock { $0.wake = wake }
    }

    public func wake() {
        state.withLock { $0.wake }?()
    }

    public func park(_ taskID: UUID) {
        state.withLock { _ = $0.parked.insert(taskID) }
        wake()
    }

    public func unpark(_ taskID: UUID) {
        state.withLock { _ = $0.parked.remove(taskID) }
    }
}
