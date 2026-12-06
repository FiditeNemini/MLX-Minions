import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Testing

// RT-013, ST-009: Continue / follow-up. A finished task is continued by a new task that carries its
// conversation; the earlier task is never changed or re-run. Behaviour from Minions' `engine.rs`
// (`continue_task`, `earlier_turns`, `follow_up_continues_the_conversation_with_the_same_grants`).

/// Answers from the conversation it is sent, so a follow-up's answer depends on the earlier turns.
private final class RecallModel: ChatModel {
    let modelName = "recall"
    func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        let last = request.messages.last?.content ?? ""
        let reply: String
        if last.contains("my name?") {
            let told = request.messages.filter { $0.role == .user }.compactMap { message -> String? in
                guard let range = message.content.range(of: "My name is ") else { return nil }
                return String(message.content[range.upperBound...].prefix { $0.isLetter })
            }
            reply = told.last.map { "Your name is \($0)." } ?? "I don't know."
        } else {
            reply = "Nice to meet you."
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(.text(reply))
            continuation.yield(finished())
            continuation.finish()
        }
    }
}

private func user(_ text: String) -> ChatMessage { ChatMessage(role: .user, content: text) }
private func assistant(_ text: String, calls: [String] = []) -> ChatMessage {
    ChatMessage(
        role: .assistant,
        content: text,
        toolCalls: calls.map { ToolCall(id: $0, name: "read_file", argumentsJSON: "{}") }
    )
}
private func tool(_ id: String, _ text: String) -> ChatMessage {
    ChatMessage(role: .tool, content: text, toolCallID: id)
}

@Suite struct ContinuationHistoryTests {
    @Test func carriesTheConversationInOrderWithToolTurns() throws {
        let earlier = [user("read a"), assistant("", calls: ["c1"]), tool("c1", "A"), assistant("a says A")]
        let carried = try ContinuationHistory.carry(earlier, followUp: "louder")
        #expect(carried.messages == earlier)
        #expect(!carried.changed)
    }

    @Test func closesToolCallsThatNeverGotAResultAndDropsStrayResults() throws {
        let earlier = [
            user("go"),
            assistant("", calls: ["c1", "c2"]), tool("c1", "one"),
            // c2 never answered, then a stray result for a call nobody made.
            user("an answer"), tool("zz", "stray"),
            assistant("", calls: ["c3"]),  // interrupted mid tool call
        ]
        let carried = try ContinuationHistory.carry(earlier, followUp: "go on")
        #expect(
            carried.messages == [
                user("go"),
                assistant("", calls: ["c1", "c2"]), tool("c1", "one"),
                tool("c2", ContinuationHistory.notRunResult),
                user("an answer"),
                assistant("", calls: ["c3"]), tool("c3", ContinuationHistory.notRunResult),
            ]
        )
        #expect(carried.placeholders == 2)
        #expect(carried.orphans == 1)
        #expect(carried.changed)
    }

    @Test func shortensLongEarlierToolResultsWithAMarker() throws {
        let limits = ContinuationHistory.Limits(bytes: 100_000, messages: 50, toolResultBytes: 10)
        let earlier = [
            user("go"), assistant("", calls: ["c1"]), tool("c1", String(repeating: "é", count: 20)),
        ]
        let carried = try ContinuationHistory.carry(earlier, followUp: "more", limits: limits)
        let result = carried.messages[2].content
        #expect(result.hasPrefix(String(repeating: "é", count: 5) + "\n"))
        #expect(result.hasSuffix("[Earlier tool result shortened from 40 bytes.]"))
        #expect(carried.shortened == 1)
    }

    @Test func overTheLimitKeepsTheFirstRequestAndTheMostRecentWholeTurns() throws {
        let limits = ContinuationHistory.Limits(bytes: 60, messages: 50, toolResultBytes: 1_000)
        let earlier = [
            user("first request"),  // 13
            assistant("old answer that is long enough to drop"),  // 38
            user("second"),  // 6
            assistant("", calls: ["c1"]), tool("c1", "result"),  // 2 + 9 + 6 + 2 = 19
            assistant("latest"),  // 6
        ]
        let carried = try ContinuationHistory.carry(earlier, followUp: "next", limits: limits)
        // 13 + 4 reserved; then from the end: 6, 21 (call and result), 6 fit (50 of 60); the 38-byte
        // answer does not.
        #expect(
            carried.messages == [
                user("first request"), user("second"),
                assistant("", calls: ["c1"]), tool("c1", "result"), assistant("latest"),
            ]
        )
        #expect(carried.omitted == 1)
        // No tool result is ever kept without its call.
        let byCount = ContinuationHistory.Limits(bytes: 100_000, messages: 4, toolResultBytes: 1_000)
        let few = try ContinuationHistory.carry(earlier, followUp: "next", limits: byCount)
        #expect(few.messages == [user("first request"), assistant("latest")])
        #expect(few.omitted == 4)
    }

    @Test func refusesWhenTheFirstRequestAndFollowUpAloneDoNotFit() {
        let limits = ContinuationHistory.Limits(bytes: 10, messages: 50, toolResultBytes: 1_000)
        #expect(throws: ContinuationError.historyTooLarge(limit: 10)) {
            try ContinuationHistory.carry([user("a long first request")], followUp: "x", limits: limits)
        }
    }

    @Test func theStandardLimitIsExplicit() {
        #expect(
            ContinuationHistory.Limits.standard == .init(bytes: 65_536, messages: 200, toolResultBytes: 4_000)
        )
    }
}

@Suite struct ContinuationTests {
    private func queue(_ rig: Rig, _ model: any ChatModel, tools: [any ToolHandler] = []) -> TaskQueue {
        TaskQueue(loop: AgentLoop(stores: rig.stores, model: model, tools: ToolRegistry(tools)))
    }

    private func settle(_ rig: Rig, _ id: UUID) async throws -> TaskRecord {
        #expect(try await eventually { try await rig.stores.tasks.task(id: id)?.state.isTerminal == true })
        return try #require(try await rig.stores.tasks.task(id: id))
    }

    @Test func aFollowUpDependsOnTheEarlierConversation() async throws {
        let rig = try await Rig.make()
        let queue = queue(rig, RecallModel())
        await queue.start()
        let first = try await queue.submit(NewTask(agentID: rig.agent.id, request: "Hello. My name is Ada."))
        let firstDone = try await settle(rig, first.id)
        #expect(firstDone.finalAnswer == "Nice to meet you.")

        let next = try await queue.continueTask(
            ContinueTask(taskID: first.id, followUp: "  What is my name?  ")
        )
        #expect(next.continuesTaskID == first.id)
        #expect(next.request == "What is my name?")
        #expect(next.usage == .zero)
        let done = try await settle(rig, next.id)
        #expect(done.state == .completed)
        #expect(done.finalAnswer == "Your name is Ada.")

        // The new task holds the whole conversation; the earlier one is untouched.
        let messages = try #require(try await rig.stores.tasks.detail(id: next.id)).messages
        #expect(
            messages.map(\.content) == [
                "Hello. My name is Ada.", "Nice to meet you.", "What is my name?", "Your name is Ada.",
            ]
        )
        let earlier = try #require(try await rig.stores.tasks.detail(id: first.id))
        #expect(earlier.task == firstDone)
        #expect(earlier.messages.count == 2)
        await queue.stop()
    }

    @Test func failedInterruptedAndCancelledTasksCanBeContinued() async throws {
        let rig = try await Rig.make()
        let failed = try await rig.task("will fail")
        _ = try await rig.loop(LoopScriptModel([.fail])).run(taskID: failed.id)
        let cancelled = try await rig.task("will be cancelled")
        _ = try await rig.stores.lifecycle.move(taskID: cancelled.id, to: .cancelled, by: .user)
        let interrupted = try await rig.task("will be interrupted")
        _ = try await rig.stores.lifecycle.interrupt(taskID: interrupted.id)

        let queue = queue(rig, LoopScriptModel([]))  // not started: nothing runs
        for earlier in [failed, cancelled, interrupted] {
            let before = try #require(try await rig.stores.tasks.detail(id: earlier.id))
            let next = try await queue.continueTask(ContinueTask(taskID: earlier.id, followUp: "try again"))
            #expect(next.state == .queued)
            #expect(next.continuesTaskID == earlier.id)
            let carried = try #require(try await rig.stores.tasks.detail(id: next.id)).messages
            #expect(carried.map(\.content) == [earlier.request, "try again"])
            // Never mutated, never requeued.
            #expect(try await rig.stores.tasks.detail(id: earlier.id) == before)
        }
    }

    // rt-006: a follow-up can bring images; they go on its request message only.
    @Test func aFollowUpCarriesItsImages() async throws {
        let rig = try await Rig.make()
        let earlier = try await rig.task("look at this")
        _ = try await rig.stores.lifecycle.move(taskID: earlier.id, to: .cancelled, by: .user)
        let picture = ChatImage(
            file: URL(fileURLWithPath: "/tmp/b.png"),
            mediaType: "image/png",
            width: 4,
            height: 4,
            source: "attached: b.png"
        )
        let queue = queue(rig, LoopScriptModel([]))  // not started: nothing runs
        let next = try await queue.continueTask(
            ContinueTask(taskID: earlier.id, followUp: "and this one", images: [picture])
        )
        let messages = try #require(try await rig.stores.tasks.detail(id: next.id)).messages
        #expect(messages.map(\.content) == ["look at this", "and this one"])
        #expect(messages.map(\.images) == [[], [picture]])

        let tooMany = Array(repeating: picture, count: TaskLimits.maxImagesPerMessage + 1)
        await #expect(throws: (any Error).self) {
            try await queue.continueTask(ContinueTask(taskID: earlier.id, followUp: "more", images: tooMany))
        }
    }

    @Test func aTaskThatIsNotFinishedIsRefused() async throws {
        let rig = try await Rig.make()
        let queue = queue(rig, LoopScriptModel([]))
        let queued = try await rig.task("q")
        let running = try await rig.task("r")
        _ = try await rig.stores.lifecycle.move(taskID: running.id, to: .running, by: .system)
        let waiting = try await rig.task("w")
        _ = try await rig.stores.lifecycle.move(taskID: waiting.id, to: .running, by: .system)
        _ = try await rig.stores.lifecycle.move(taskID: waiting.id, to: .waiting, by: .system)
        for (task, state) in [(queued, TaskState.queued), (running, .running), (waiting, .waiting)] {
            await #expect(throws: ContinuationError.notFinished(taskID: task.id, state: state)) {
                try await queue.continueTask(ContinueTask(taskID: task.id, followUp: "more"))
            }
        }
        await #expect(throws: TaskStoreError.taskNotFound(rig.agent.id)) {
            try await queue.continueTask(ContinueTask(taskID: rig.agent.id, followUp: "more"))
        }
        #expect(try await rig.stores.tasks.tasks(state: nil, agentID: nil).count == 3)
    }

    @Test func theFollowUpIsValidated() async throws {
        let rig = try await Rig.make()
        let queue = queue(rig, LoopScriptModel([]))
        let task = try await rig.task()
        _ = try await rig.stores.lifecycle.move(taskID: task.id, to: .cancelled, by: .user)
        await #expect(throws: ContinuationError.emptyFollowUp) {
            try await queue.continueTask(ContinueTask(taskID: task.id, followUp: " \n "))
        }
        let long = String(repeating: "x", count: TaskLimits.maxFollowUpBytes + 1)
        await #expect(throws: ContinuationError.followUpTooLarge(limit: TaskLimits.maxFollowUpBytes)) {
            try await queue.continueTask(ContinueTask(taskID: task.id, followUp: long))
        }
    }

    @Test func aSubtaskIsContinuedThroughItsParent() async throws {
        let rig = try await Rig.make()
        let parent = try await rig.task("parent")
        let child = try await rig.stores.lifecycle.create(
            NewTask(agentID: rig.agent.id, request: "child", parentID: parent.id),
            by: .system
        )
        _ = try await rig.stores.lifecycle.move(taskID: child.id, to: .cancelled, by: .user)
        await #expect(throws: ContinuationError.subtask(child.id)) {
            try await queue(rig, LoopScriptModel([])).continueTask(
                ContinueTask(taskID: child.id, followUp: "x")
            )
        }
    }

    @Test func grantsAreKeptByDefaultAndCheckedAgain() async throws {
        let rig = try await Rig.make()  // the agent allows workspaceRead only
        let queue = queue(rig, LoopScriptModel([]))
        let earlier = try await rig.task("read", grants: [.workspaceRead])
        _ = try await rig.stores.lifecycle.move(taskID: earlier.id, to: .cancelled, by: .user)

        let same = try await queue.continueTask(ContinueTask(taskID: earlier.id, followUp: "again"))
        #expect(same.grants == [.workspaceRead])
        let none = try await queue.continueTask(ContinueTask(taskID: earlier.id, followUp: "x", grants: []))
        #expect(none.grants.isEmpty)
        await #expect(throws: TaskStoreError.self) {
            try await queue.continueTask(
                ContinueTask(taskID: earlier.id, followUp: "x", grants: [.messaging])
            )
        }

        // The user narrows the agent: the earlier grant is no longer accepted, not silently kept.
        var narrowed = rig.agent
        narrowed.allowedCapabilities = []
        try await rig.stores.agents.saveAgent(narrowed)
        await #expect(throws: TaskStoreError.invalid("Scout may not be granted: workspaceRead.")) {
            try await queue.continueTask(ContinueTask(taskID: earlier.id, followUp: "again"))
        }
        // D-021: a follow-up runs from the agent as it is now, so widening the agent widens what
        // the user may grant its follow-ups (never by itself: the default stays the earlier grants).
        narrowed.allowedCapabilities = [.workspaceRead, .messaging]
        try await rig.stores.agents.saveAgent(narrowed)
        let kept = try await queue.continueTask(ContinueTask(taskID: earlier.id, followUp: "again"))
        #expect(kept.grants == [.workspaceRead])
        let wider = try await queue.continueTask(
            ContinueTask(taskID: earlier.id, followUp: "x", grants: [.workspaceRead, .messaging])
        )
        #expect(wider.grants == [.workspaceRead, .messaging])
    }

    @Test func takesTheLiveAgentAndKeepsWorkspaceAndArtifactsWithAFreshBudget() async throws {
        let rig = try await Rig.make()
        let folder = URL(fileURLWithPath: "/tmp/minions-continue-demo", isDirectory: true)
        let earlier = try await rig.stores.lifecycle.create(
            NewTask(
                agentID: rig.agent.id,
                request: "r",
                budget: TaskBudget(maxSteps: 3),
                workspace: folder
            ),
            by: .user
        )
        _ = try await rig.stores.tasks.recordUsage(taskID: earlier.id, delta: TaskUsage(steps: 2, tokens: 99))
        _ = try await rig.stores.lifecycle.move(taskID: earlier.id, to: .cancelled, by: .user)
        let saved = try await rig.stores.artifacts.put(
            Data("notes".utf8),
            draft: ArtifactDraft(name: "notes.txt", taskID: earlier.id, agentID: rig.agent.id)
        )
        var edited = rig.agent
        edited.instructions = "Changed later."
        try await rig.stores.agents.saveAgent(edited)

        let queue = queue(rig, LoopScriptModel([]))
        let next = try await queue.continueTask(
            ContinueTask(taskID: earlier.id, followUp: "go on", budget: TaskBudget(maxSteps: 7))
        )
        #expect(next.workspace?.path == folder.path)
        // D-021: a fresh copy of the agent as it is now, not the earlier task's copy.
        #expect(next.agentSnapshot?.instructions == "Changed later.")
        let before = try #require(try await rig.stores.tasks.detail(id: earlier.id)).task
        #expect(before.agentSnapshot?.instructions == "Be brief.")
        #expect(next.budget.maxSteps == 7)
        #expect(next.usage == .zero)
        let reader = ArtifactReader(taskID: next.id, agentID: rig.agent.id)
        #expect(try await rig.stores.artifacts.canRead(id: saved.id, by: reader))

        // Along a chain, the artifacts come too.
        _ = try await rig.stores.lifecycle.move(taskID: next.id, to: .cancelled, by: .user)
        let third = try await queue.continueTask(ContinueTask(taskID: next.id, followUp: "and again"))
        let thirdReader = ArtifactReader(taskID: third.id, agentID: rig.agent.id)
        #expect(try await rig.stores.artifacts.canRead(id: saved.id, by: thirdReader))
    }

    @Test func anInterruptionMidToolCallIsCarriedWellFormed() async throws {
        let rig = try await Rig.make()
        let earlier = try await rig.task("read it", grants: [.workspaceRead])
        _ = try await rig.stores.lifecycle.move(taskID: earlier.id, to: .running, by: .system)
        _ = try await rig.stores.tasks.appendMessage(
            taskID: earlier.id,
            role: .user,
            content: "read it",
            toolCallID: nil
        )
        _ = try await rig.stores.tasks.appendMessage(
            taskID: earlier.id,
            role: .assistant,
            content: "",
            toolCallID: nil,
            toolCalls: [ToolCall(id: "call_1", name: "read_file", argumentsJSON: #"{"path":"a"}"#)]
        )
        _ = try await rig.stores.lifecycle.interrupt(taskID: earlier.id)  // quit mid tool call

        let model = LoopScriptModel([answerTurn("done now")])
        let queue = queue(rig, model)
        await queue.start()
        let next = try await queue.continueTask(ContinueTask(taskID: earlier.id, followUp: "carry on"))
        #expect(try await settle(rig, next.id).finalAnswer == "done now")
        let sent = try #require(model.requests.first).messages
        #expect(sent.map(\.role) == [.system, .user, .assistant, .tool, .user])
        #expect(sent[3].toolCallID == "call_1")
        #expect(sent[3].content == ContinuationHistory.notRunResult)
        #expect(sent[4].content == "carry on")
        // The repair is recorded on the new task.
        let steps = try #require(try await rig.stores.tasks.detail(id: next.id)).steps
        #expect(steps.first?.kind == .note)
        #expect(steps.first?.content.contains("closed 1 unfinished tool calls") == true)
        await queue.stop()
    }

    @Test func aChainOfTwoContinuationsCarriesTheWholeChainIncludingToolTurns() async throws {
        let rig = try await Rig.make()
        let read = FakeTool("read_file", requires: .workspaceRead, outcome: .result("Hello."))
        let model = LoopScriptModel([
            callTurn("read_file", id: "read-1"), answerTurn("The fixture says hello."),
            answerTurn("HELLO."),
            answerTurn("hello!"),
        ])
        let queue = queue(rig, model, tools: [read])
        await queue.start()
        let first = try await queue.submit(
            NewTask(agentID: rig.agent.id, request: "Read fixture.txt", grants: [.workspaceRead])
        )
        _ = try await settle(rig, first.id)
        let second = try await queue.continueTask(
            ContinueTask(taskID: first.id, followUp: "Now say it louder")
        )
        #expect(try await settle(rig, second.id).finalAnswer == "HELLO.")
        let third = try await queue.continueTask(ContinueTask(taskID: second.id, followUp: "Now softer"))
        #expect(try await settle(rig, third.id).finalAnswer == "hello!")

        // Minions' own expectation for the second turn, then the chain.
        let secondSent = model.requests[2].messages
        #expect(secondSent.map(\.role) == [.system, .user, .assistant, .tool, .assistant, .user])
        #expect(secondSent[3].content == "Hello.")
        #expect(secondSent[4].content == "The fixture says hello.")
        #expect(secondSent[5].content == "Now say it louder")
        #expect(!model.requests[2].tools.isEmpty)  // still has the read grant
        let thirdSent = model.requests[3].messages
        #expect(
            thirdSent.map(\.content).dropFirst() == [
                "Read fixture.txt", "", "Hello.", "The fixture says hello.", "Now say it louder", "HELLO.",
                "Now softer",
            ]
        )
        #expect(try await rig.stores.tasks.task(id: third.id)?.continuesTaskID == second.id)
        await queue.stop()
    }

    @Test func anOversizedConversationIsBoundedAndTheOmissionRecorded() async throws {
        let rig = try await Rig.make()
        let earlier = try await rig.task("first request")
        _ = try await rig.stores.lifecycle.move(taskID: earlier.id, to: .running, by: .system)
        _ = try await rig.stores.tasks.appendMessage(
            taskID: earlier.id,
            role: .user,
            content: "first request",
            toolCallID: nil
        )
        let big = String(repeating: "b", count: 40_000)
        for _ in 0..<3 {
            _ = try await rig.stores.tasks.appendMessage(
                taskID: earlier.id,
                role: .assistant,
                content: big,
                toolCallID: nil
            )
        }
        _ = try await rig.stores.lifecycle.move(taskID: earlier.id, to: .completed, by: .system)

        let next = try await queue(rig, LoopScriptModel([])).continueTask(
            ContinueTask(taskID: earlier.id, followUp: "summarise")
        )
        let detail = try #require(try await rig.stores.tasks.detail(id: next.id))
        #expect(detail.messages.map(\.content) == ["first request", big, "summarise"])
        #expect(detail.steps.map(\.kind) == [.note])
        #expect(detail.steps[0].content.contains("left out 2 from the middle"))
    }

    @Test func continuingIsAuditedAndItsStatusEventCarriesNoContent() async throws {
        let rig = try await Rig.make()
        let earlier = try await rig.task("secret request")
        _ = try await rig.stores.lifecycle.move(taskID: earlier.id, to: .cancelled, by: .user)
        let mark = try await rig.stores.status.latestSequence()
        let next = try await queue(rig, LoopScriptModel([])).continueTask(
            ContinueTask(taskID: earlier.id, followUp: "secret follow-up")
        )
        let events = try await rig.stores.status.events(after: mark, limit: 10)
        #expect(events.map(\.event) == [.followUp])
        #expect(events.map(\.state) == [.queued])
        let encoded = String(decoding: try JSONEncoder().encode(events), as: UTF8.self)
        #expect(!encoded.contains("secret"))

        let entries = try await rig.stores.audit.entries(matching: .all, before: nil, limit: 50)
        let entry = try #require(entries.first { $0.action == .taskContinued })
        #expect(entry.taskID == next.id)
        #expect(entry.actor == .user)
        #expect(entry.detail.values["continues"] == .string(earlier.id.uuidString))
        #expect(entry.detail.values["carried"] == .int(1))
        let audit = String(decoding: try JSONEncoder().encode(entries), as: UTF8.self)
        #expect(!audit.contains("secret"))
        #expect(try await rig.stores.audit.verify().isIntact)
    }
}
