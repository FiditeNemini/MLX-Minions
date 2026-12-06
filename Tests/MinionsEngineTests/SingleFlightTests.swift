import Foundation
import Testing

@testable import MinionsEngine

// RT-001: one generation at a time; a cancelled caller leaves the queue at once.

/// Ordered record of what happened, shared by concurrent tasks.
private final class Timeline: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []
    var events: [String] { lock.withLock { _events } }
    func add(_ event: String) { lock.withLock { _events.append(event) } }
}

/// Waits until `condition` holds, polling briefly; fails the test after a second.
private func eventually(_ condition: @Sendable () -> Bool) async throws {
    for _ in 0..<200 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("condition never held")
}

@Test func concurrentCallersRunOneAtATimeInArrivalOrder() async throws {
    let gate = SingleFlight()
    let timeline = Timeline()
    try await gate.acquire()
    var tasks: [Task<Void, Error>] = []
    for name in ["b", "c", "d"] {
        tasks.append(
            Task {
                try await gate.acquire()
                defer { gate.release() }
                timeline.add("\(name) start")
                try await Task.sleep(for: .milliseconds(10))
                timeline.add("\(name) end")
            }
        )
        let expected = tasks.count
        try await eventually { gate.waiting == expected }
    }
    #expect(timeline.events.isEmpty, "nothing runs while the slot is held")
    gate.release()
    for task in tasks { try await task.value }
    #expect(timeline.events == ["b start", "b end", "c start", "c end", "d start", "d end"])
    #expect(!gate.isBusy && gate.waiting == 0)
}

@Test func cancellingAWaiterRemovesItWithoutDisturbingTheHolder() async throws {
    let gate = SingleFlight()
    try await gate.acquire()
    let waiter = Task { try await gate.acquire() }
    try await eventually { gate.waiting == 1 }

    waiter.cancel()

    await #expect(throws: CancellationError.self) { try await waiter.value }
    #expect(gate.waiting == 0)
    #expect(gate.isBusy, "the holder still owns the slot")
    gate.release()
    #expect(!gate.isBusy, "a cancelled waiter is never handed the slot")
    try await gate.acquire()
    gate.release()
}

@Test func anAlreadyCancelledCallerNeverTakesTheSlot() async throws {
    let gate = SingleFlight()
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        try await gate.acquire()
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(!gate.isBusy && gate.waiting == 0)
}

@Test func cancellationRacingTheQueueNeverLeaksTheSlot() async throws {
    // Many waiters cancelled at random moments; afterwards the gate must be free and empty.
    let gate = SingleFlight()
    try await gate.acquire()
    let tasks = (0..<50).map { _ in
        Task {
            try await gate.acquire()
            gate.release()
        }
    }
    for (index, task) in tasks.enumerated() where index % 2 == 0 { task.cancel() }
    gate.release()
    for task in tasks { _ = try? await task.value }
    #expect(!gate.isBusy && gate.waiting == 0)
}

@Suite struct SingleFlightTryTests {
    @Test func tryAcquireTakesOnlyAFreeSlot() async throws {
        let gate = SingleFlight()
        #expect(gate.tryAcquire())
        #expect(!gate.tryAcquire(), "held")
        gate.release()
        try await gate.acquire()
        #expect(!gate.tryAcquire())
        gate.release()
        #expect(gate.tryAcquire())
        gate.release()
    }
}

@Suite struct SlotLimitTests {
    @Test func aLimitOfNLetsNInAndQueuesTheRest() async throws {
        let gate = SingleFlight(limit: 2)
        try await gate.acquire()
        try await gate.acquire()
        #expect(gate.inUse == 2 && gate.isBusy)
        let third = Task { try await gate.acquire() }
        #expect(try await eventually { gate.waiting == 1 })
        gate.release()
        try await third.value
        #expect(gate.inUse == 2 && gate.waiting == 0)
        gate.release()
        gate.release()
        #expect(gate.inUse == 0 && !gate.isBusy)
    }

    @Test func raisingTheLimitAdmitsWaiters() async throws {
        let gate = SingleFlight(limit: 1)
        try await gate.acquire()
        let second = Task { try await gate.acquire() }
        #expect(try await eventually { gate.waiting == 1 })
        gate.setLimit(2)
        try await second.value
        #expect(gate.inUse == 2)
        gate.release()
        gate.release()
    }

    @Test func tryAcquireRespectsTheLimit() {
        let gate = SingleFlight(limit: 2)
        #expect(gate.tryAcquire() && gate.tryAcquire() && !gate.tryAcquire())
        gate.release()
        gate.release()
    }
}
