import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Testing

@Suite struct MinionsStoresTests {
    @Test func defaultDirectoryIsNamedAfterTheApp() {
        let url = MinionsStores.defaultDirectory(environment: [:])
        #expect(url.lastPathComponent == "MLX-Minions")
        #expect(url.deletingLastPathComponent().lastPathComponent == "Application Support")
        #expect(MinionsStores.defaultDirectory(environment: ["MINIONS_DATA": "/tmp/x"]).path == "/tmp/x")
    }

    @Test func openCreatesAPrivateFolderAndSurvivesReopen() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("stores-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = "com.willdee.minions.tests.\(UUID().uuidString)"
        let agent = AgentProfile(name: "Scout", instructions: "Look around.")
        do {
            let stores = try MinionsStores.open(directory: dir, keychainService: service)
            try await stores.agents.saveAgent(agent)
        }
        let mode = try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int
        #expect(mode == 0o700)
        let reopened = try MinionsStores.open(directory: dir, keychainService: service)
        #expect(try await reopened.agents.agents() == [agent])
    }

    @Test func launchRecoveryInterruptsLeftoverTasksOnce() async throws {
        let stores = try MinionsStores.inMemory()
        let engine = MinionsEngine(backend: StubBackend(), stores: stores)
        let agent = AgentProfile(name: "Scout", instructions: "")
        try await stores.agents.saveAgent(agent)
        let queued = try await stores.lifecycle.create(NewTask(agentID: agent.id, request: "a"), by: .user)
        let running = try await stores.lifecycle.create(NewTask(agentID: agent.id, request: "b"), by: .user)
        _ = try await stores.lifecycle.move(taskID: running.id, to: .running, by: .system)

        let report = try await engine.recoverAtLaunch()
        #expect(report.interruptedTasks == [running.id])
        // D-112: the queued task never started, so it stays queued.
        #expect(try await stores.tasks.nextQueued()?.id == queued.id)
        #expect(try await stores.tasks.task(id: running.id)?.state == .failed)
        #expect(try await engine.recoverAtLaunch().interruptedTasks.isEmpty)
        #expect(try await stores.audit.verify().isIntact)
    }
}

// p8-templates (RT-019).
@Suite struct TemplateStoreTests {
    @Test func templatesAreSavedListedByNameAndDeleted() async throws {
        let stores = try MinionsStores.inMemory()
        let b = TaskTemplate(name: "beta", agentID: UUID(), request: "b", grants: [.sandbox], taskType: .code)
        let a = TaskTemplate(name: "Alpha", agentID: UUID(), request: "a", grants: [], taskType: .general)
        try await stores.templates.save(b)
        try await stores.templates.save(a)
        #expect(try await stores.templates.templates().map(\.name) == ["Alpha", "beta"])
        var renamed = b
        renamed.name = "Gamma"
        try await stores.templates.save(renamed)
        #expect(try await stores.templates.templates().map(\.name) == ["Alpha", "Gamma"])
        try await stores.templates.delete(id: a.id)
        #expect(try await stores.templates.templates().map(\.id) == [b.id])
        await #expect(throws: TaskStoreError.self) {
            try await stores.templates.save(
                TaskTemplate(name: "", agentID: UUID(), request: "x", grants: [], taskType: .general)
            )
        }
    }
}
