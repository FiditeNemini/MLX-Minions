import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Synchronization
import Testing

/// Answers after a gate opens; records order and how many generations overlap.
private final class GatedModel: ChatModel {
    let modelName = "gated"
    private struct State {
        var order: [String] = []
        var inFlight = 0
        var peak = 0
        var open = false
    }
    private let state = Mutex(State())
    init(open: Bool) { state.withLock { $0.open = open } }

    var order: [String] { state.withLock { $0.order } }
    var peak: Int { state.withLock { $0.peak } }
    var inFlight: Int { state.withLock { $0.inFlight } }
    func release() { state.withLock { $0.open = true } }

    func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        let name = request.messages.last?.content ?? ""
        state.withLock {
            $0.order.append(name)
            $0.inFlight += 1
            $0.peak = max($0.peak, $0.inFlight)
        }
        return AsyncThrowingStream { continuation in
            let work = Task {
                defer { self.state.withLock { $0.inFlight -= 1 } }
                while !self.state.withLock({ $0.open }) {
                    try await Task.sleep(for: .milliseconds(2))
                }
                continuation.yield(.text("re: " + name))
                continuation.yield(finished())
                continuation.finish()
            }
            continuation.onTermination = { _ in work.cancel() }
        }
    }
}

@Suite struct TaskQueueTests {
    private func settled(_ rig: Rig, _ ids: [UUID]) async throws -> Bool {
        try await eventually {
            for id in ids where try await rig.stores.tasks.task(id: id)?.state.isTerminal != true {
                return false
            }
            return true
        }
    }

    private func queue(_ rig: Rig, _ model: any ChatModel, tools: [any ToolHandler] = [], max: Int = 3)
        -> TaskQueue
    {
        TaskQueue(
            loop: AgentLoop(stores: rig.stores, model: model, tools: ToolRegistry(tools)),
            maxConcurrent: max
        )
    }

    @Test func runsQueuedTasksOldestFirst() async throws {
        let rig = try await Rig.make()
        let model = GatedModel(open: true)
        let queue = queue(rig, model, max: 1)
        var ids: [UUID] = []
        for name in ["one", "two", "three"] { ids.append(try await rig.task(name).id) }
        await queue.start()
        #expect(try await settled(rig, ids))
        await queue.stop()
        #expect(model.order == ["one", "two", "three"])
    }

    @Test func respectsMaxConcurrentAndRunsEachTaskOnce() async throws {
        let rig = try await Rig.make()
        let model = GatedModel(open: false)
        let queue = queue(rig, model, max: 2)
        var ids: [UUID] = []
        for name in ["a", "b", "c", "d"] { ids.append(try await rig.task(name).id) }
        await queue.start()
        #expect(try await eventually { model.inFlight == 2 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.inFlight == 2 && model.order.count == 2)
        model.release()
        #expect(try await settled(rig, ids))
        await queue.stop()
        #expect(model.peak == 2)
        #expect(model.order.sorted() == ["a", "b", "c", "d"])
        for id in ids { #expect(try await rig.stores.tasks.task(id: id)?.usage.steps == 1) }
    }

    @Test func hintStartsTasksCreatedAfterStart() async throws {
        let rig = try await Rig.make()
        let queue = queue(rig, GatedModel(open: true))
        await queue.start()
        let task = try await rig.task("late")
        await queue.enqueueHint()
        #expect(try await settled(rig, [task.id]))
        #expect(try await rig.stores.tasks.task(id: task.id)?.state == .completed)
        await queue.stop()
    }

    @Test func cancelsQueuedAndRunningTasksAndNeverRestartsThem() async throws {
        let rig = try await Rig.make()
        let model = GatedModel(open: false)
        let queue = queue(rig, model, max: 1)
        let running = try await rig.task("running")
        let queued = try await rig.task("queued")
        await queue.start()
        #expect(try await eventually { model.inFlight == 1 })

        try await queue.cancel(taskID: queued.id)
        #expect(try await rig.stores.tasks.task(id: queued.id)?.state == .cancelled)

        try await queue.cancel(taskID: running.id)
        #expect(try await eventually { try await rig.stores.tasks.task(id: running.id)?.state == .cancelled })

        model.release()
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.order == ["running"])
        #expect(try await rig.stores.tasks.task(id: queued.id)?.state == .cancelled)
        await queue.stop()
    }

    @Test func cancelsAWaitingTask() async throws {
        let rig = try await Rig.make()
        let ask = FakeTool("ask_user", outcome: .askUser(question: "q?"))
        let queue = queue(rig, LoopScriptModel([callTurn("ask_user")]), tools: [ask])
        let task = try await rig.task()
        await queue.start()
        #expect(try await eventually { try await rig.stores.tasks.task(id: task.id)?.state == .waiting })
        try await queue.cancel(taskID: task.id)
        #expect(try await rig.stores.tasks.task(id: task.id)?.state == .cancelled)
        await queue.stop()
    }

    @Test func answeredTaskRunsAgainButFinishedTasksDoNot() async throws {
        let rig = try await Rig.make()
        let ask = FakeTool("ask_user", outcome: .askUser(question: "q?"))
        let model = LoopScriptModel([callTurn("ask_user"), answerTurn("thanks")])
        let loop = AgentLoop(stores: rig.stores, model: model, tools: ToolRegistry([ask]))
        let queue = TaskQueue(loop: loop)
        let task = try await rig.task()
        await queue.start()
        #expect(try await eventually { try await rig.stores.tasks.task(id: task.id)?.state == .waiting })
        try await loop.answer(taskID: task.id, text: "yes")
        await queue.enqueueHint()
        #expect(try await eventually { try await rig.stores.tasks.task(id: task.id)?.state == .completed })
        await queue.enqueueHint()
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.requests.count == 2)
        await queue.stop()
    }

    // D-017: quitting is an interruption, not a cancellation by the user.
    @Test func stopMarksRunningTasksInterruptedAndKeepsTheirHistory() async throws {
        let rig = try await Rig.make()
        let model = GatedModel(open: false)
        let queue = queue(rig, model, max: 1)
        let running = try await rig.task("first")
        let queued = try await rig.task("second")
        await queue.start()
        #expect(try await eventually { model.inFlight == 1 })
        let before = try await rig.stores.status.latestSequence()
        await queue.stop()

        let stopped = try #require(try await rig.stores.tasks.task(id: running.id))
        #expect(stopped.state == .failed)
        #expect(stopped.failureReason == interruptedTaskReason)
        #expect(await queue.runningCount == 0)
        // The generation is told to stop; its own task winds down a moment later.
        #expect(try await eventually { model.inFlight == 0 })
        let events = try await rig.stores.status.events(after: before, limit: 20)
        #expect(events.filter { $0.taskID == running.id }.map(\.event) == [.interrupted])
        #expect(!events.contains { $0.state == .cancelled })
        // The request is still there for a follow-up; nothing was thrown away.
        let detail = try #require(try await rig.stores.tasks.detail(id: running.id))
        #expect(detail.messages.map(\.content) == ["first"])
        // A task still queued at quit never started, so it stays queued through launch recovery
        // (D-112): it starts when a slot is free, or on Resume if agents are paused.
        #expect(try await rig.stores.tasks.task(id: queued.id)?.state == .queued)
        #expect(try await rig.stores.lifecycle.recoverInterrupted().isEmpty)
        #expect(try await rig.stores.tasks.task(id: queued.id)?.state == .queued)
        #expect(try await rig.stores.audit.verify().isIntact)
    }

    @Test func stopLeavesAWaitingTaskWaiting() async throws {
        let rig = try await Rig.make()
        let model = LoopScriptModel([callTurn("ask_user", args: #"{"question":"Which?"}"#)])
        let queue = queue(rig, model, tools: [AskUserTool()])
        let task = try await rig.task()
        await queue.start()
        #expect(try await eventually { try await rig.stores.tasks.task(id: task.id)?.state == .waiting })
        await queue.stop()
        #expect(try await rig.stores.tasks.task(id: task.id)?.state == .waiting)
    }

    @Test func submitRefusesGrantsTheAgentMayNotHoldAndStartsWhatItAccepts() async throws {
        let rig = try await Rig.make()  // the agent allows workspaceRead only
        let model = LoopScriptModel([answerTurn("ok")])
        let queue = queue(rig, model)
        await queue.start()
        await #expect(throws: TaskStoreError.self) {
            try await queue.submit(NewTask(agentID: rig.agent.id, request: "x", grants: [.webFetch]))
        }
        #expect(try await rig.stores.tasks.tasks(state: nil, agentID: nil).isEmpty)
        let task = try await queue.submit(
            NewTask(agentID: rig.agent.id, request: "y", grants: [.workspaceRead])
        )
        #expect(try await settled(rig, [task.id]))
        await queue.stop()
    }

    @Test func answerThroughTheQueueResumesTheTask() async throws {
        let rig = try await Rig.make()
        let model = LoopScriptModel([
            callTurn("ask_user", args: #"{"question":"Which?"}"#), answerTurn("the blue one"),
        ])
        let queue = queue(rig, model, tools: [AskUserTool()])
        await queue.start()
        let task = try await queue.submit(NewTask(agentID: rig.agent.id, request: "pick"))
        #expect(try await eventually { try await rig.stores.tasks.task(id: task.id)?.state == .waiting })
        try await queue.answer(taskID: task.id, text: "blue")
        #expect(try await settled(rig, [task.id]))
        #expect(try await rig.stores.tasks.task(id: task.id)?.finalAnswer == "the blue one")
        await queue.stop()
    }

    @Test func theEngineBuildsAQueueThatRunsATaskOnTheStubBackend() async throws {
        let stores = try MinionsStores.inMemory()
        // D-099: search_help is offered when the front-end supplies the guide (app and CLI do).
        struct NoGuide: HelpSearching { func search(_ query: String, limit: Int) -> [HelpPassage] { [] } }
        let engine = MinionsEngine(backend: StubBackend(), stores: stores, help: NoGuide())
        let tools = engine.allTools(
            coordinator: TaskCoordinator(),
            sandboxes: engine.makeSandboxSessions(),
            web: engine.makeWebSessions()
        )
        let builtin = Dictionary(uniqueKeysWithValues: BuiltinTools.all.map { ($0.name, $0) })
        // Every tool is a published contract, and every published one is offered.
        #expect(tools.allSatisfy { builtin[$0.spec.name] == $0.spec })
        #expect(Set(builtin.keys).subtracting(tools.map(\.spec.name)).isEmpty)
        // The host tools alone never include a sandbox tool.
        #expect(
            engine.hostTools(coordinator: TaskCoordinator()).allSatisfy { $0.spec.requires != .sandbox }
        )
        let agent = AgentProfile(name: "Stub", instructions: "")
        try await stores.agents.saveAgent(agent)
        _ = try await engine.recoverAtLaunch()
        let queue = engine.makeTaskQueue()
        await queue.start()
        let task = try await queue.submit(NewTask(agentID: agent.id, request: "ping"))
        #expect(try await eventually { try await stores.tasks.task(id: task.id)?.state == .completed })
        #expect(try await stores.tasks.task(id: task.id)?.finalAnswer?.contains("ping") == true)
        await queue.stop()
    }
}

@Suite struct TaskQueueLimitTests {
    @Test func theLimitCanBeChangedAndIsClamped() async throws {
        let rig = try await Rig.make()
        let queue = TaskQueue(loop: rig.loop(LoopScriptModel([])), maxConcurrent: 3)
        #expect(await queue.concurrencyLimit == 3)
        await queue.setMaxConcurrent(6)
        #expect(await queue.concurrencyLimit == 6)
        await queue.setMaxConcurrent(0)
        #expect(await queue.concurrencyLimit == 1)
        await queue.setMaxConcurrent(99)
        #expect(await queue.concurrencyLimit == 16)
    }
}
