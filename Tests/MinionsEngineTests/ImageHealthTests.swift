import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Synchronization
import Testing

// p8-image-health (OP-002, D-049).

private let toolchain = SandboxImage(
    reference: "example.org/toolchain@sha256:" + String(repeating: "a", count: 64),
    digest: "sha256:" + String(repeating: "a", count: 64)
)

/// A runtime whose images can go missing and whose pulls can fail.
private final class MaintainedRuntime: SandboxRuntime, SandboxImageMaintenance {
    struct State {
        var available = true
        var present: Set<String> = []
        var pullFails = false
        var pulls = 0
    }
    let state = Mutex(State())
    let runtimeName = "test"
    let limits = SandboxLimits.default
    var defaultImage: SandboxImage { toolchain }

    func availability() async -> SandboxAvailability {
        state.withLock { $0.available } ? .available(version: "1") : .unavailable(reason: "stopped")
    }
    func create(taskID: UUID) async throws -> any TaskSandbox {
        throw MinionsError.sandboxUnavailable("test")
    }
    func removeLeftovers(keeping activeTaskIDs: Set<UUID>) async throws -> [String] { [] }

    func condition(of image: SandboxImage) async -> ImageCondition {
        state.withLock { $0.present.contains(image.digest) } ? .ready : .missing
    }
    func pullDefaultImage() async throws {
        let fails = state.withLock { s in
            s.pulls += 1
            if !s.pullFails { s.present.insert(toolchain.digest) }
            return s.pullFails
        }
        if fails { throw MinionsError.sandboxUnavailable("network down") }
    }
}

private final class Clock: Sendable {
    let value = Mutex(Date(timeIntervalSince1970: 1_000_000))
    var now: Date { value.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { value.withLock { $0 += seconds } }
}

@Suite struct ImageHealthTests {
    private func monitor(
        _ runtime: MaintainedRuntime,
        _ stores: EngineStores,
        idle: Bool = true,
        clock: Clock = Clock()
    )
        -> ImageHealthMonitor
    {
        ImageHealthMonitor(
            runtime: runtime,
            toolsets: stores.toolsets,
            audit: stores.audit,
            isIdle: { idle },
            now: { clock.now }
        )
    }

    @Test func aMissingToolchainIsPulledWhenIdleAndAudited() async throws {
        let stores = try MinionsStores.inMemory()
        let runtime = MaintainedRuntime()
        let health = monitor(runtime, stores)
        #expect(await health.check().images.first?.condition == .missing)
        let report = await health.heal()
        #expect(report.images.first?.condition == .ready)
        #expect(report.isHealthy)
        #expect(report.lastRepair == "Downloaded the pinned toolchain image.")
        #expect(
            !(try await stores.audit.entries(
                matching: AuditFilter(action: .imageRepaired),
                before: nil,
                limit: 10
            ).isEmpty)
        )
        // Healthy: nothing more to do.
        _ = await health.heal()
        #expect(runtime.state.withLock { $0.pulls } == 1)
    }

    @Test func nothingIsPulledWhileTasksRunOrTheServiceIsStopped() async throws {
        let stores = try MinionsStores.inMemory()
        let busy = MaintainedRuntime()
        _ = await monitor(busy, stores, idle: false).heal()
        #expect(busy.state.withLock { $0.pulls } == 0)

        let stopped = MaintainedRuntime()
        stopped.state.withLock { $0.available = false }
        let report = await monitor(stopped, stores).heal()
        #expect(report.images.first?.condition == .unknown)
        #expect(!report.isHealthy)
        #expect(stopped.state.withLock { $0.pulls } == 0)
    }

    @Test func failedPullsBackOffUnlessForced() async throws {
        let stores = try MinionsStores.inMemory()
        let runtime = MaintainedRuntime()
        runtime.state.withLock { $0.pullFails = true }
        let clock = Clock()
        let health = monitor(runtime, stores, clock: clock)
        let first = await health.heal()
        #expect(first.lastRepair?.hasPrefix("Couldn't download") == true)
        #expect(first.retryAfter == clock.now.addingTimeInterval(120))
        _ = await health.heal()
        #expect(runtime.state.withLock { $0.pulls } == 1)  // backing off
        clock.advance(121)
        let second = await health.heal()
        #expect(runtime.state.withLock { $0.pulls } == 2)
        #expect(second.retryAfter == clock.now.addingTimeInterval(240))
        _ = await health.heal(force: true)
        #expect(runtime.state.withLock { $0.pulls } == 3)
    }

    @Test func tickWaitsForTheInterval() async throws {
        let stores = try MinionsStores.inMemory()
        let runtime = MaintainedRuntime()
        runtime.state.withLock { $0.present = [toolchain.digest] }
        let clock = Clock()
        let health = monitor(runtime, stores, clock: clock)
        #expect(await health.tick() != nil)
        #expect(await health.tick() == nil)
        clock.advance(ImageHealthMonitor.interval)
        #expect(await health.tick() != nil)
    }

    @Test func aRuntimeWithoutMaintenanceReportsOnlyTheService() async throws {
        let stores = try MinionsStores.inMemory()
        let health = ImageHealthMonitor(
            runtime: StubSandboxRuntime(),
            toolsets: stores.toolsets,
            audit: stores.audit,
            isIdle: { true }
        )
        let report = await health.heal()
        #expect(report.images.isEmpty)
    }
}
