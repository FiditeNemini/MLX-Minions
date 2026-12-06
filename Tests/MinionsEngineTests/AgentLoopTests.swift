import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Synchronization
import Testing

// MARK: - Fakes shared with TaskQueueTests

struct LoopScriptError: Error, LocalizedError {
    var errorDescription: String? { "the scripted failure" }
}

enum LoopScriptTurn: Sendable {
    case events([GenerationEvent])
    case fail
    /// Yields nothing until the consuming task is cancelled.
    case hang
}

final class LoopScriptModel: ChatModel {
    let modelName = "scripted"
    private let turns: Mutex<[LoopScriptTurn]>
    private let seen = Mutex<[GenerationRequest]>([])
    /// D-096: the context window it reports (nil: unknown).
    let window: Int?

    init(_ turns: [LoopScriptTurn], window: Int? = nil) {
        self.turns = Mutex(turns)
        self.window = window
    }

    func contextWindow(for modelID: String?) async -> Int? { window }

    var requests: [GenerationRequest] { seen.withLock { $0 } }

    func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        seen.withLock { $0.append(request) }
        let turn = turns.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        return AsyncThrowingStream { continuation in
            switch turn {
            case .events(let events):
                for event in events { continuation.yield(event) }
                continuation.finish()
            case .fail: continuation.finish(throwing: LoopScriptError())
            case .hang, nil: break  // an exhausted script hangs, so a stray extra call is visible
            }
        }
    }
}

func finished(_ prompt: Int = 10, _ completion: Int = 5) -> GenerationEvent {
    .finished(GenerationStats(promptTokens: prompt, completionTokens: completion))
}

func answerTurn(_ text: String) -> LoopScriptTurn { .events([.text(text), finished()]) }

func callTurn(_ name: String, args: String = "{}", id: String = "c1") -> LoopScriptTurn {
    .events([.toolCall(ToolCall(id: id, name: name, argumentsJSON: args)), finished()])
}

final class FakeTool: ToolHandler {
    let spec: ToolSpec
    private let outcome: ToolOutcome
    private let count = Mutex(0)
    init(_ name: String, requires: Capability? = nil, outcome: ToolOutcome = .result("done")) {
        spec = ToolSpec(name: name, description: name, parametersJSONSchema: "{}", requires: requires)
        self.outcome = outcome
    }
    var calls: Int { count.withLock { $0 } }
    func call(argumentsJSON: String, context: ToolContext) async throws -> ToolOutcome {
        count.withLock { $0 += 1 }
        return outcome
    }
}

struct Rig {
    let stores: EngineStores
    let agent: AgentProfile

    static func make() async throws -> Rig {
        let stores = try MinionsStores.inMemory()
        let agent = AgentProfile(
            name: "Scout",
            instructions: "Be brief.",
            allowedCapabilities: [.workspaceRead]
        )
        try await stores.agents.saveAgent(agent)
        return Rig(stores: stores, agent: agent)
    }

    func task(
        _ request: String = "hello",
        grants: Set<Capability> = [],
        budget: TaskBudget = TaskBudget()
    ) async throws -> TaskRecord {
        try await stores.lifecycle.create(
            NewTask(agentID: agent.id, request: request, grants: grants, budget: budget),
            by: .user
        )
    }

    func loop(_ model: LoopScriptModel, tools: [any ToolHandler] = []) -> AgentLoop {
        AgentLoop(stores: stores, model: model, tools: ToolRegistry(tools))
    }
}

func eventually(
    _ timeout: Duration = .seconds(5),
    _ condition: @Sendable () async throws -> Bool
) async throws -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if try await condition() { return true }
        try await Task.sleep(for: .milliseconds(5))
    }
    return false
}

// MARK: - Tests

@Suite struct AgentLoopTests {
    @Test func plainAnswerCompletesTheTask() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task("what is 2+2?")
        let model = LoopScriptModel([answerTurn("4")])
        let done = try await rig.loop(model).run(taskID: task.id)

        #expect(done.state == .completed)
        #expect(done.finalAnswer == "4")
        #expect(done.usage.steps == 1)
        #expect(done.usage.tokens == 15)
        let first = try #require(model.requests.first)
        #expect(first.messages.map(\.role) == [.system, .user])
        #expect(first.messages[0].content.contains("Be brief."))
        #expect(first.messages[1].content == "what is 2+2?")
    }

    // UAT 30 Nov: the Improver called read_artifact {"id":"1"} ~15 times until the step limit.
    // The same failing call (tool + arguments) is warned about on its 3rd failure and ends the
    // task on its 5th, with a fixed reason the problem miner counts.
    @Test func repeatingTheSameFailingCallIsStopped() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task("find it")
        let tool = FakeTool("read_thing", outcome: .failure("No such thing."))
        let model = LoopScriptModel(
            (1...6).map { callTurn("read_thing", args: #"{"id":"1"}"#, id: "c\($0)") }
        )
        let done = try await rig.loop(model, tools: [tool]).run(taskID: task.id)
        #expect(done.state == .failed)
        #expect(done.failureReason == AgentLoop.repeatedFailureReason)
        #expect(model.requests.count == 5)
        let third = model.requests[3].messages.last?.content ?? ""
        #expect(third.contains("failed 3 times"))
        #expect(ProblemMiner.kind(ofFailure: AgentLoop.repeatedFailureReason) == .repeatedFailingCall)
    }

    @Test func differentArgumentsAreNotRepeats() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task("find it")
        let tool = FakeTool("read_thing", outcome: .failure("No such thing."))
        let model = LoopScriptModel(
            (1...6).map { callTurn("read_thing", args: #"{"id":"\#($0)"}"#, id: "c\($0)") } + [
                answerTurn("gave up")
            ]
        )
        let done = try await rig.loop(model, tools: [tool]).run(taskID: task.id)
        #expect(done.state == .completed)
    }

    @Test func toolCallThenAnswer() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task(grants: [.workspaceRead])
        let tool = FakeTool("read_file", requires: .workspaceRead, outcome: .result("file body"))
        let model = LoopScriptModel([callTurn("read_file"), answerTurn("it says file body")])
        let done = try await rig.loop(model, tools: [tool]).run(taskID: task.id)

        #expect(done.state == .completed)
        #expect(tool.calls == 1)
        #expect(done.usage.toolCalls == 1 && done.usage.steps == 2)
        let second = try #require(model.requests.last)
        #expect(second.messages.last?.role == .tool)
        #expect(second.messages.last?.content == "file body")
        #expect(second.messages.last?.toolCallID == "c1")
        #expect(model.requests[0].tools.map(\.name) == ["read_file"])
        let detail = try #require(try await rig.stores.tasks.detail(id: task.id))
        let kinds = detail.steps.map(\.kind)
        #expect(kinds.contains(.toolCall) && kinds.contains(.toolResult))
        let audit = try await rig.stores.audit.entries(
            matching: AuditFilter(taskID: task.id, action: .toolCall),
            before: nil,
            limit: 10
        )
        #expect(audit.map(\.outcome) == [.ok])
    }

    @Test func ungrantedToolIsRefusedAuditedAndNeverRun() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task(grants: [])
        let tool = FakeTool("read_file", requires: .workspaceRead)
        let model = LoopScriptModel([
            callTurn("read_file", args: #"{"path":"secret-name.txt"}"#), answerTurn("ok, no access"),
        ])
        let done = try await rig.loop(model, tools: [tool]).run(taskID: task.id)

        #expect(done.state == .completed)
        #expect(tool.calls == 0)
        let toolMessage = try #require(model.requests.last?.messages.last)
        #expect(toolMessage.role == .tool && toolMessage.content.contains("no workspaceRead grant"))
        let audit = try await rig.stores.audit.entries(
            matching: AuditFilter(taskID: task.id, action: .toolCall),
            before: nil,
            limit: 10
        )
        #expect(audit.map(\.outcome) == [.denied])
        let json = String(decoding: try JSONEncoder().encode(audit[0].detail), as: UTF8.self)
        #expect(json.contains("read_file") && json.contains("not_granted"))
        #expect(!json.contains("secret-name"))
    }

    @Test func unknownToolIsRefusedAndTheLoopContinues() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let model = LoopScriptModel([callTurn("teleport"), answerTurn("fine")])
        let done = try await rig.loop(model).run(taskID: task.id)
        #expect(done.state == .completed)
        #expect(model.requests.last?.messages.last?.content == "There is no tool named teleport.")
    }

    // tool-call-repair: a turn whose only call could not be read is not a final answer.
    @Test func anUnreadableToolCallIsSentBackAndTheModelRetries() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task(grants: [.workspaceRead])
        let tool = FakeTool("read_file", requires: .workspaceRead, outcome: .result("body"))
        let model = LoopScriptModel([
            .events([
                .text("Reading it."), .malformedToolCall(reason: "read_file needs the argument path"),
                finished(),
            ]),
            callTurn("read_file"),
            answerTurn("done"),
        ])
        let done = try await rig.loop(model, tools: [tool]).run(taskID: task.id)

        #expect(done.state == .completed)
        #expect(done.finalAnswer == "done")
        #expect(tool.calls == 1)
        let retry = try #require(model.requests.dropFirst().first)
        let correction = try #require(retry.messages.last)
        #expect(correction.role == .user)
        #expect(correction.content.contains("read_file needs the argument path"))
        #expect(retry.messages.dropLast().last?.content == "Reading it.")
        let audit = try await rig.stores.audit.entries(
            matching: AuditFilter(taskID: task.id, action: .toolCall),
            before: nil,
            limit: 10
        )
        #expect(audit.map(\.outcome).sorted { $0.rawValue < $1.rawValue } == [.denied, .ok])
        let json = String(decoding: try JSONEncoder().encode(audit.map(\.detail)), as: UTF8.self)
        #expect(json.contains("malformed_call"))
    }

    @Test func repeatedUnreadableToolCallsFailTheTask() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let bad = LoopScriptTurn.events([
            .malformedToolCall(reason: "no tool call could be read"), finished(),
        ])
        let model = LoopScriptModel([bad, bad, bad, answerTurn("never")])
        let done = try await rig.loop(model).run(taskID: task.id)

        #expect(done.state == .failed)
        #expect(done.failureReason == "the model's tool calls could not be read: no tool call could be read")
        #expect(model.requests.count == AgentLoop.maxUnreadableToolCallTurns)
    }

    @Test func aReadableCallInTheSameTurnRunsWithoutACorrection() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let tool = FakeTool("noop")
        let model = LoopScriptModel([
            .events([
                .malformedToolCall(reason: "no tool call could be read"),
                .toolCall(ToolCall(id: "c1", name: "noop", argumentsJSON: "{}")),
                finished(),
            ]),
            answerTurn("ok"),
        ])
        let done = try await rig.loop(model, tools: [tool]).run(taskID: task.id)
        #expect(done.state == .completed)
        #expect(tool.calls == 1)
        #expect(model.requests.last?.messages.last?.role == .tool)
    }

    @Test func stepBudgetFailsTheTaskAndStopsCallingTheModel() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task(budget: TaskBudget(maxSteps: 2))
        let tool = FakeTool("noop")
        let model = LoopScriptModel([
            callTurn("noop", id: "a"), callTurn("noop", id: "b"), answerTurn("never"),
        ])
        let done = try await rig.loop(model, tools: [tool]).run(taskID: task.id)

        #expect(done.state == .failed)
        #expect(done.failureReason == "budget: step limit reached")
        #expect(model.requests.count == 2)
    }

    @Test func tokenBudgetFailsTheTask() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task(budget: TaskBudget(maxTokens: 15))
        let tool = FakeTool("noop")
        let model = LoopScriptModel([callTurn("noop"), answerTurn("never")])
        let done = try await rig.loop(model, tools: [tool]).run(taskID: task.id)

        #expect(done.state == .failed)
        #expect(done.failureReason == "budget: token limit reached")
        #expect(model.requests.count == 1)
    }

    @Test func wallClockBudgetUsesTheInjectedClock() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task(budget: TaskBudget(maxWallClockSeconds: 60))
        let ticks = Mutex(0)
        let loop = AgentLoop(
            stores: rig.stores,
            model: LoopScriptModel([callTurn("noop"), answerTurn("never")]),
            tools: ToolRegistry([FakeTool("noop")]),
            now: {
                ticks.withLock {
                    $0 += 1
                    return Date(timeIntervalSince1970: Double($0) * 100)
                }
            }
        )
        let done = try await loop.run(taskID: task.id)
        #expect(done.state == .failed)
        #expect(done.failureReason == "budget: time limit reached")
    }

    @Test func askUserWaitsThenAnswerRequeuesAndTheNextRunSeesIt() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let ask = FakeTool("ask_user", outcome: .askUser(question: "Which file?"))
        let later = FakeTool("later")
        let model = LoopScriptModel([
            .events([
                .toolCall(ToolCall(id: "q", name: "ask_user", argumentsJSON: "{}")),
                .toolCall(ToolCall(id: "x", name: "later", argumentsJSON: "{}")), finished(),
            ]),
            answerTurn("Done with notes.md"),
        ])
        let loop = rig.loop(model, tools: [ask, later])

        let waiting = try await loop.run(taskID: task.id)
        #expect(waiting.state == .waiting)
        #expect(later.calls == 0)
        let paused = try #require(try await rig.stores.tasks.detail(id: task.id))
        #expect(paused.steps.map(\.kind).contains(.question))
        // Every call of the turn has a result, so the stored conversation is well formed.
        #expect(paused.messages.filter { $0.role == .tool }.map(\.toolCallID) == ["q", "x"])
        #expect(paused.messages.last?.content.hasPrefix("Not run") == true)

        let queued = try await loop.answer(taskID: task.id, text: "notes.md")
        #expect(queued.state == .queued)
        #expect(model.requests.count == 1)  // answering does not start the task

        let done = try await loop.run(taskID: task.id)
        #expect(done.state == .completed && done.finalAnswer == "Done with notes.md")
        let last = try #require(model.requests.last)
        #expect(last.messages.contains { $0.role == .user && $0.content == "notes.md" })
        #expect(last.messages.filter { $0.content == "hello" }.count == 1)
        let answered = try await rig.stores.audit.entries(
            matching: AuditFilter(taskID: task.id, action: .taskAnswered),
            before: nil,
            limit: 5
        )
        #expect(answered.count == 1)
    }

    // p3-toolcalls: the model sees its calls as structured tool-call turns, never as prose.
    @Test func toolCallsReachTheModelAsStructuredTurns() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let tool = FakeTool("probe")
        let model = LoopScriptModel([
            .events([
                .text("Let me check."),
                .toolCall(ToolCall(id: "a", name: "probe", argumentsJSON: #"{"n":1}"#)),
                .toolCall(ToolCall(id: "a", name: "probe", argumentsJSON: #"{"n":2}"#)),
                .toolCall(ToolCall(id: "", name: "probe", argumentsJSON: "{}")), finished(),
            ]),
            answerTurn("done"),
        ])
        _ = try await rig.loop(model, tools: [tool]).run(taskID: task.id)

        let second = try #require(model.requests.last).messages
        #expect(second.map(\.role) == [.system, .user, .assistant, .tool, .tool, .tool])
        let assistant = second[2]
        #expect(assistant.content == "Let me check.")
        #expect(!assistant.content.contains("tool call"))
        #expect(assistant.toolCalls.map(\.name) == ["probe", "probe", "probe"])
        #expect(assistant.toolCalls.map(\.argumentsJSON) == [#"{"n":1}"#, #"{"n":2}"#, "{}"])
        // A repeated or empty id from the model is replaced, so each result names one call.
        let ids = assistant.toolCalls.map(\.id)
        #expect(ids[0] == "a" && Set(ids).count == 3 && !ids.contains(""))
        #expect(second[3...].map(\.toolCallID) == ids)
        // And it is stored that way, so a later run rebuilds the same conversation.
        let stored = try #require(try await rig.stores.tasks.detail(id: task.id)).messages
        #expect(stored[1].toolCalls == assistant.toolCalls)
    }

    @Test func aResumedTaskRebuildsItsToolCallTurnsFromTheStore() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let model = LoopScriptModel([
            callTurn("ask_user", args: #"{"question":"Which?"}"#, id: "q1"),
            callTurn("ask_user", args: #"{"question":"Sure?"}"#, id: "q1"),
        ])
        let loop = rig.loop(model, tools: [AskUserTool()])
        _ = try await loop.run(taskID: task.id)
        _ = try await loop.answer(taskID: task.id, text: "blue")
        let again = try await loop.run(taskID: task.id)
        #expect(again.state == .waiting)

        let resumed = try #require(model.requests.last).messages
        #expect(resumed.map(\.role) == [.system, .user, .assistant, .tool, .user])
        #expect(resumed[2].toolCalls.map(\.id) == ["q1"])
        #expect(resumed[3].toolCallID == "q1")
        // The second run knows "q1" is taken, even though it came from the store.
        let stored = try #require(try await rig.stores.tasks.detail(id: task.id)).messages
        let ids = stored.flatMap { $0.toolCalls.map(\.id) }
        #expect(ids.count == 2 && Set(ids).count == 2)
    }

    // D-018: the task runs from the agent profile copied at submit.
    @Test func theTaskRunsFromTheAgentCopyTakenAtSubmit() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task(grants: [.workspaceRead])
        var edited = rig.agent
        edited.instructions = "Be verbose."
        edited.allowedCapabilities = []
        try await rig.stores.agents.saveAgent(edited)

        let tool = FakeTool("read_file", requires: .workspaceRead)
        let model = LoopScriptModel([callTurn("read_file"), answerTurn("ok")])
        _ = try await rig.loop(model, tools: [tool]).run(taskID: task.id)
        let first = try #require(model.requests.first)
        #expect(first.messages[0].content.contains("Be brief."))
        #expect(!first.messages[0].content.contains("Be verbose."))
        // Grants are intersected with the copy's allowed capabilities, not the edited agent's.
        #expect(first.tools.map(\.name) == ["read_file"])
        #expect(tool.calls == 1)
    }

    @Test func theTasksWorkspaceAndSamplingReachToolsAndModel() async throws {
        let rig = try await Rig.make()
        let folder = URL(fileURLWithPath: "/tmp/minions-workspace-probe", isDirectory: true)
        let task = try await rig.stores.lifecycle.create(
            NewTask(agentID: rig.agent.id, request: "look", workspace: folder),
            by: .user
        )
        let seen = Mutex<URL?>(nil)
        struct Probe: ToolHandler {
            let seen: @Sendable (URL?) -> Void
            var spec: ToolSpec {
                ToolSpec(name: "probe", description: "", parametersJSONSchema: "{}", requires: nil)
            }
            func call(argumentsJSON: String, context: ToolContext) async throws -> ToolOutcome {
                seen(context.workspace)
                return .result("ok")
            }
        }
        let model = LoopScriptModel([callTurn("probe"), answerTurn("ok")])
        let loop = AgentLoop(
            stores: rig.stores,
            model: model,
            tools: ToolRegistry([Probe(seen: { url in seen.withLock { $0 = url } })]),
            options: AgentLoopOptions(sampling: Sampling(topP: 0.9, topK: 40), enableThinking: false)
        )
        _ = try await loop.run(taskID: task.id)
        #expect(seen.withLock { $0 }?.path == folder.path)
        #expect(model.requests.allSatisfy { $0.sampling == Sampling(topP: 0.9, topK: 40) })
        #expect(model.requests.allSatisfy { $0.enableThinking == false })
    }

    @Test func askUserToolValidatesItsQuestion() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let context = ToolContext(task: task, agent: rig.agent)
        let tool = AskUserTool()
        #expect(tool.spec.requires == nil)
        #expect(
            try await tool.call(argumentsJSON: #"{"question":"  Which file? "}"#, context: context)
                == .askUser(question: "Which file?")
        )
        for bad in ["{}", #"{"question":"   "}"#, #"{"question":7}"#] {
            guard case .failure = try await tool.call(argumentsJSON: bad, context: context) else {
                Issue.record("accepted \(bad)")
                continue
            }
        }
        let long =
            #"{"question":""# + String(repeating: "x", count: AskUserTool.maxQuestionBytes + 1) + #""}"#
        guard case .failure = try await tool.call(argumentsJSON: long, context: context) else {
            Issue.record("accepted an oversized question")
            return
        }
    }

    // p3-gate: queued behind the model is a status event on a running task, not a state.
    @Test func waitingForTheModelIsPublishedThenResumed() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let model = LoopScriptModel([
            .events([.waitingForModel, .waitingForModel, .text("hi"), finished()])
        ])
        let done = try await rig.loop(model).run(taskID: task.id)
        #expect(done.state == .completed && done.finalAnswer == "hi")
        let events = try await rig.stores.status.events(after: 0, limit: 50).filter { $0.taskID == task.id }
        #expect(events.map(\.event) == [.queued, .started, .waiting, .resumed, .finished])
        let waiting = try #require(events.first { $0.event == .waiting })
        #expect(waiting.state == .running && waiting.reason == .modelSlot)
        #expect(events.first { $0.event == .resumed }?.reason == nil)
    }

    @Test func answerRequiresAWaitingTask() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let loop = rig.loop(LoopScriptModel([]))
        await #expect(throws: TaskStoreError.self) {
            try await loop.answer(taskID: task.id, text: "hi")
        }
    }

    @Test func runRequiresAQueuedTask() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let loop = rig.loop(LoopScriptModel([answerTurn("a")]))
        _ = try await loop.run(taskID: task.id)
        await #expect(throws: TaskStoreError.self) { try await loop.run(taskID: task.id) }
    }

    @Test func cancellationMidGenerationCancelsTheTask() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let model = LoopScriptModel([.hang])
        let loop = rig.loop(model)
        let run = Task { try await loop.run(taskID: task.id) }
        #expect(try await eventually { model.requests.count == 1 })
        run.cancel()
        let done = try await run.value
        #expect(done.state == .cancelled)
        #expect(done.failureReason == nil)
    }

    @Test func modelErrorFailsTheTask() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let done = try await rig.loop(LoopScriptModel([.fail])).run(taskID: task.id)
        #expect(done.state == .failed)
        #expect(done.failureReason == "the scripted failure")
    }

    @Test func emptyModelTurnFailsTheTask() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let model = LoopScriptModel([.events([finished()]), answerTurn("never")])
        let done = try await rig.loop(model).run(taskID: task.id)
        #expect(done.state == .failed)
        #expect(done.failureReason == "the model returned nothing")
        #expect(model.requests.count == 1)
    }

    @Test func reasoningNeverBecomesTheAnswerOrContext() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let tool = FakeTool("noop")
        let model = LoopScriptModel([
            .events([
                .reasoning("PRIVATE-THOUGHT"),
                .toolCall(ToolCall(id: "c", name: "noop", argumentsJSON: "{}")),
                finished(),
            ]),
            .events([.reasoning("more thinking"), .text("Final."), finished()]),
        ])
        let done = try await rig.loop(model, tools: [tool]).run(taskID: task.id)
        #expect(done.finalAnswer == "Final.")
        #expect(!(model.requests.last?.messages.contains { $0.content.contains("PRIVATE-THOUGHT") } ?? true))
        let detail = try #require(try await rig.stores.tasks.detail(id: task.id))
        #expect(detail.steps.contains { $0.kind == .note && $0.content == "PRIVATE-THOUGHT" })
    }

    @Test func oversizedToolResultIsTruncatedWithAMarker() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let big = String(repeating: "é", count: AgentLoop.maxToolResultBytes)
        let model = LoopScriptModel([callTurn("big"), answerTurn("ok")])
        _ = try await rig.loop(model, tools: [FakeTool("big", outcome: .result(big))]).run(taskID: task.id)
        let handed = try #require(model.requests.last?.messages.last?.content)
        #expect(handed.utf8.count < AgentLoop.maxToolResultBytes + 400)
        #expect(handed.contains("[cut to fit the model's context") && handed.hasSuffix("page the output.]"))
    }

    @Test func statusEventsAreContentFreeAndTheAuditChainVerifies() async throws {
        let rig = try await Rig.make()
        let secret = "ZEBRA-SECRET-7731"
        let task = try await rig.task("please handle \(secret)", grants: [.workspaceRead])
        let tool = FakeTool("read_file", requires: .workspaceRead, outcome: .result("body \(secret)"))
        let model = LoopScriptModel([
            callTurn("read_file", args: #"{"p":"\#(secret)"}"#), answerTurn("answer \(secret)"),
        ])
        _ = try await rig.loop(model, tools: [tool]).run(taskID: task.id)

        let events = try await rig.stores.status.events(after: 0, limit: 500)
        #expect(!events.isEmpty)
        let json = String(decoding: try JSONEncoder().encode(events), as: UTF8.self)
        #expect(!json.contains(secret))
        #expect(json.contains("toolResult") || json.contains("tool_result"))
        let all = try await rig.stores.audit.entries(matching: .all, before: nil, limit: 500)
        #expect(!String(decoding: try JSONEncoder().encode(all), as: UTF8.self).contains(secret))
        #expect(try await rig.stores.audit.verify().isIntact)
    }
}
