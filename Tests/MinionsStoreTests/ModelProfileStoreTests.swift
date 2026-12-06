import Foundation
import GRDB
import MinionsCore
import MinionsEngine
import Testing

@testable import MinionsStore

// RT-007 (D-036): profiles are versioned and append-only; agents and tasks keep their model.

@Suite struct ModelProfileStoreTests {
    @Test func savesAreNewVersionsPerModelAndType() async throws {
        let stores = try MinionsStores.inMemory()
        let store = stores.modelProfiles
        let v1 = try await store.save(
            ModelProfile(model: "m", taskType: .general, settings: .init(temperature: 0.1))
        )
        let v2 = try await store.save(
            ModelProfile(model: "m", taskType: .general, settings: .init(temperature: 0.2))
        )
        let c1 = try await store.save(
            ModelProfile(model: "m", taskType: .code, settings: .init(temperature: 0.3))
        )
        #expect(v1.version == 1 && v2.version == 2 && c1.version == 1)
        let all = try await store.profiles()
        #expect(all.count == 3)
        let current = try await store.current(for: "m", type: .general)
        #expect(current?.settings.temperature == 0.2)
    }

    @Test func anInvalidProfileIsRefused() async throws {
        let store = try MinionsStores.inMemory().modelProfiles
        await #expect(throws: TaskStoreError.self) {
            _ = try await store.save(
                ModelProfile(model: "m", taskType: .general, settings: .init(temperature: 9))
            )
        }
        await #expect(throws: TaskStoreError.self) {
            _ = try await store.save(ModelProfile(model: "../m", taskType: .general, settings: .init()))
        }
    }

    @Test func versionsCannotBeChangedOrDeleted() async throws {
        let database = try MinionsDatabase.inMemory()
        let store = GRDBModelProfileStore(database: database)
        _ = try await store.save(ModelProfile(model: "m", taskType: .general, settings: .init()))
        await #expect(throws: (any Error).self) {
            try await database.writer.write { try $0.execute(sql: "UPDATE model_profiles SET version = 9") }
        }
        await #expect(throws: (any Error).self) {
            try await database.writer.write { try $0.execute(sql: "DELETE FROM model_profiles") }
        }
    }

    @Test func agentsAndTasksKeepTheirModel() async throws {
        let stores = try MinionsStores.inMemory()
        let agent = AgentProfile(name: "Coder", instructions: "", model: "big")
        try await stores.agents.saveAgent(agent)
        let stored = try await stores.agents.agent(id: agent.id)
        #expect(stored?.model == "big")
        await #expect(throws: TaskStoreError.self) {
            try await stores.agents.saveAgent(AgentProfile(name: "Bad", instructions: "", model: "a/b"))
        }

        let task = try await stores.lifecycle.create(
            NewTask(agentID: agent.id, request: "go", taskType: .code),
            by: .user
        )
        #expect(task.taskType == .code && task.modelID == nil)
        #expect(task.agentSnapshot?.model == "big")
        let profile = ModelProfile(
            model: "big",
            taskType: .code,
            version: 1,
            settings: .init(temperature: 0.1)
        )
        let recorded = try await stores.tasks.recordModel(
            taskID: task.id,
            ModelChoice(modelID: "big", profile: profile)
        )
        #expect(recorded.modelID == "big" && recorded.modelProfile == profile)
        let again = try await stores.tasks.recordModel(
            taskID: task.id,
            ModelChoice(modelID: "other", profile: nil)
        )
        #expect(again.modelID == "big", "recorded once")
    }
}
