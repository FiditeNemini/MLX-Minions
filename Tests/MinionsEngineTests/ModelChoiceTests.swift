import Foundation
import MinionsCore
import MinionsStore
import Synchronization
import Testing

@testable import MinionsEngine

// RT-007 (D-036): a task runs on its agent's model or the default, recorded once; a missing model
// fails the task (no silent switch, ST-009); the model profile for the task's type drives it.

final class TestCatalog: ModelCatalog {
    private let state: Mutex<(ids: [String], fallback: String?)>
    init(_ ids: [String], default fallback: String?) { state = Mutex((ids, fallback)) }
    func set(_ ids: [String], default fallback: String?) { state.withLock { $0 = (ids, fallback) } }
    func installed() async -> [ModelEntry] {
        state.withLock { $0.ids.map { ModelEntry(id: $0, sizeBytes: 1) } }
    }
    func defaultModelID() async -> String? { state.withLock { $0.fallback } }
}

private func loop(_ rig: Rig, _ model: LoopScriptModel, _ catalog: TestCatalog) -> AgentLoop {
    AgentLoop(stores: rig.stores, model: model, tools: ToolRegistry([]), models: catalog)
}

@Suite struct ModelChoiceTests {
    @Test func aTaskRunsOnTheDefaultAndRecordsIt() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let model = LoopScriptModel([answerTurn("hi")])
        let done = try await loop(rig, model, TestCatalog(["small", "big"], default: "small")).run(
            taskID: task.id
        )
        #expect(done.state == .completed)
        #expect(done.modelID == "small")
        #expect(model.requests.first?.modelID == "small")
    }

    @Test func anAgentsOwnModelWins() async throws {
        let rig = try await Rig.make()
        var agent = rig.agent
        agent.model = "big"
        try await rig.stores.agents.saveAgent(agent)
        let task = try await rig.task()
        let model = LoopScriptModel([answerTurn("hi")])
        let done = try await loop(rig, model, TestCatalog(["small", "big"], default: "small")).run(
            taskID: task.id
        )
        #expect(done.modelID == "big")
        #expect(model.requests.first?.modelID == "big")
    }

    @Test func aMissingAgentModelFailsTheTaskWithoutRunningAnother() async throws {
        let rig = try await Rig.make()
        var agent = rig.agent
        agent.model = "gone"
        try await rig.stores.agents.saveAgent(agent)
        let task = try await rig.task()
        let model = LoopScriptModel([answerTurn("hi")])
        let done = try await loop(rig, model, TestCatalog(["small"], default: "small")).run(taskID: task.id)
        #expect(done.state == .failed)
        #expect(done.failureReason?.contains("Scout's model gone isn't installed") == true)
        #expect(model.requests.isEmpty)
        #expect(done.modelID == nil)
    }

    @Test func noInstalledModelFailsWithWhereToGetOne() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let done = try await loop(rig, LoopScriptModel([]), TestCatalog([], default: nil)).run(
            taskID: task.id
        )
        #expect(done.state == .failed)
        #expect(done.failureReason?.contains("Download one in Setup") == true)
    }

    @Test func aResumedTaskKeepsItsModelWhenTheDefaultChanges() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let catalog = TestCatalog(["small", "big"], default: "small")
        let model = LoopScriptModel([
            callTurn("ask_user", args: #"{"question":"Which?"}"#), answerTurn("done"),
        ])
        let agentLoop = AgentLoop(
            stores: rig.stores,
            model: model,
            tools: ToolRegistry([AskUserTool()]),
            models: catalog
        )
        let waiting = try await agentLoop.run(taskID: task.id)
        #expect(waiting.state == .waiting)
        catalog.set(["small", "big"], default: "big")
        _ = try await agentLoop.answer(taskID: task.id, text: "that one")
        let done = try await agentLoop.run(taskID: task.id)
        #expect(done.modelID == "small")
        #expect(model.requests.map(\.modelID) == ["small", "small"])
    }

    @Test func theProfileForTheTasksTypeDrivesTheModel() async throws {
        let rig = try await Rig.make()
        let profiles = rig.stores.modelProfiles
        _ = try await profiles.save(
            ModelProfile(
                model: "small",
                taskType: .general,
                settings: GenerationSettings(temperature: 0.2, topK: 20, maxTokens: 900, prompt: "Be terse.")
            )
        )
        _ = try await profiles.save(
            ModelProfile(model: "small", taskType: .code, settings: GenerationSettings(temperature: 0.1))
        )
        let catalog = TestCatalog(["small"], default: "small")

        let general = try await rig.task()
        let m1 = LoopScriptModel([answerTurn("ok")])
        let g = try await loop(rig, m1, catalog).run(taskID: general.id)
        let r1 = try #require(m1.requests.first)
        #expect(r1.temperature == 0.2 && r1.sampling.topK == 20 && r1.maxTokens == 900)
        #expect(r1.messages[0].content.hasSuffix("Be terse."))
        #expect(g.modelProfile?.version == 1 && g.modelProfile?.taskType == .general)

        let research = try await rig.stores.lifecycle.create(
            NewTask(agentID: rig.agent.id, request: "look", taskType: .research),
            by: .user
        )
        let m2 = LoopScriptModel([answerTurn("ok")])
        _ = try await loop(rig, m2, catalog).run(taskID: research.id)
        #expect(m2.requests.first?.temperature == 0.2, "no research profile: the General one")

        let code = try await rig.stores.lifecycle.create(
            NewTask(agentID: rig.agent.id, request: "fix", taskType: .code),
            by: .user
        )
        let m3 = LoopScriptModel([answerTurn("ok")])
        let c = try await loop(rig, m3, catalog).run(taskID: code.id)
        let r3 = try #require(m3.requests.first)
        #expect(r3.temperature == 0.1)
        #expect(r3.maxTokens == TurnTokens.limit(window: nil), "unset fields keep the defaults (D-096)")
        #expect(c.taskType == .code && c.modelProfile?.taskType == .code)
    }

    @Test func withoutProfilesTheLoopsOptionsApply() {
        let request = AgentLoop.request(
            [],
            [],
            options: AgentLoopOptions(maxTokens: 123, temperature: 0.7, sampling: Sampling(topP: 0.9)),
            choice: ModelChoice(modelID: "m", profile: nil)
        )
        #expect(request.maxTokens == 123 && request.temperature == 0.7 && request.sampling.topP == 0.9)
        #expect(request.modelID == "m")
    }
}

@Suite struct ModelProfileTests {
    @Test func currentPrefersTheTypeThenGeneralThenNothing() {
        let a1 = ModelProfile(model: "a", taskType: .general, version: 1, settings: .init(temperature: 0.1))
        let a2 = ModelProfile(model: "a", taskType: .general, version: 2, settings: .init(temperature: 0.2))
        let ac = ModelProfile(model: "a", taskType: .code, version: 1, settings: .init(temperature: 0.3))
        let all = [a2, ac, a1]
        #expect(ModelProfile.current(for: "a", type: .general, in: all) == a2)
        #expect(ModelProfile.current(for: "a", type: .code, in: all) == ac)
        #expect(ModelProfile.current(for: "a", type: .writing, in: all) == a2)
        #expect(ModelProfile.current(for: "b", type: .general, in: all) == nil)
    }

    @Test func validationRefusesWhatASamplerCannotUse() {
        func refused(_ s: GenerationSettings) -> Bool { (try? s.validate()) == nil }
        #expect(refused(.init(temperature: 2.5)))
        #expect(refused(.init(topP: 0)))
        #expect(refused(.init(topK: 0)))
        #expect(refused(.init(minP: 1)))
        #expect(refused(.init(repetitionPenalty: 0)))
        #expect(refused(.init(maxTokens: 0)))
        #expect(refused(.init(prompt: String(repeating: "x", count: 9000))))
        #expect(
            !refused(
                .init(temperature: 0, topP: 1, topK: 40, minP: 0, repetitionPenalty: 1.1, maxTokens: 4096)
            )
        )
        for bad in ["", " a", "a/b", "..", ".hidden", "a\nb"] {
            #expect((try? ModelID.validate(bad)) == nil, "\(bad)")
        }
        #expect((try? ModelID.validate("Qwen3.5-4B-thinking-mlx-8bit")) != nil)
    }
}
