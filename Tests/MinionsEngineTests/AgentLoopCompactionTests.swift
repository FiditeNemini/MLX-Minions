import Foundation
import MinionsCore
import MinionsEngine
import Testing

// RT-008 (D-079): the loop compacts with headroom left, never touches stored messages, and
// carries on (without compacting) when the summary fails.

private struct Windowed: ChatModel {
    let base: LoopScriptModel
    let window: Int
    var modelName: String { base.modelName }
    func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        base.generate(request)
    }
    func contextWindow(for modelID: String?) async -> Int? { window }
}

@Suite struct AgentLoopCompactionTests {
    /// A 4096-token window with a 1024 reserve and turn: compacts past ~2048 estimated tokens,
    /// which two 3000-byte tool results pass.
    private let small = AgentLoopOptions(compaction: CompactionSettings(cap: 4096, reserve: 1024))
    private let bulky = FakeTool(
        "read_file",
        requires: .workspaceRead,
        outcome: .result(String(repeating: "x", count: 3000))
    )

    private func loop(_ rig: Rig, _ model: any ChatModel) -> AgentLoop {
        AgentLoop(stores: rig.stores, model: model, tools: ToolRegistry([bulky]), options: small)
    }

    @Test func compactsBeforeTheTurnThatWouldPassTheThreshold() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task("read the files", grants: [.workspaceRead])
        let script = LoopScriptModel([
            callTurn("read_file", id: "c1"),
            callTurn("read_file", id: "c2"),
            .events([.text("Read the file once; it was all x."), finished(900, 20)]),
            answerTurn("done"),
        ])
        let done = try await loop(rig, Windowed(base: script, window: 262_144)).run(taskID: task.id)

        #expect(done.state == .completed)
        let requests = script.requests
        #expect(requests.count == 4)
        let summary = requests[2]
        #expect(summary.tools.isEmpty)
        #expect(summary.enableThinking == false)
        #expect(summary.messages.last?.content.contains("read the files") == true)

        let after = requests[3].messages
        #expect(after.map(\.role) == [.system, .user, .user, .assistant, .tool])
        #expect(after[1].content == "read the files")
        #expect(after[2].content.hasPrefix(ConversationCompactor.summaryHeading))
        #expect(after[2].content.contains("it was all x"))
        #expect(after[3].toolCalls.first?.id == "c2")

        let detail = try #require(try await rig.stores.tasks.detail(id: task.id))
        #expect(detail.messages.count == 6, "stored messages are never compacted")
        let events = detail.steps.filter { $0.kind == .event }.map(\.content)
        #expect(
            events.contains {
                $0.hasPrefix("Compacted the conversation") && $0.contains("2 earlier messages")
            }
        )
        #expect(detail.steps.contains { $0.kind == .note && $0.content.contains("it was all x") })
        #expect(done.usage.steps == 3, "the summary is not a step")
        #expect(done.usage.tokens == 15 + 15 + 920 + 15)
    }

    @Test func noWindowNoCompaction() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task("read the files", grants: [.workspaceRead])
        let script = LoopScriptModel([
            callTurn("read_file", id: "c1"), callTurn("read_file", id: "c2"), answerTurn("done"),
        ])
        let done = try await loop(rig, script).run(taskID: task.id)
        #expect(done.state == .completed)
        #expect(script.requests.count == 3)
        #expect(script.requests.allSatisfy { !$0.tools.isEmpty })
    }

    @Test func compactionOffInTheOptions() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task("read the files", grants: [.workspaceRead])
        let script = LoopScriptModel([
            callTurn("read_file", id: "c1"), callTurn("read_file", id: "c2"), answerTurn("done"),
        ])
        let loop = AgentLoop(
            stores: rig.stores,
            model: Windowed(base: script, window: 4096),
            tools: ToolRegistry([bulky]),
            options: AgentLoopOptions(compaction: nil)
        )
        _ = try await loop.run(taskID: task.id)
        #expect(script.requests.count == 3)
    }

    @Test func aFailedSummaryIsALineAndTheTaskCarriesOn() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task("read the files", grants: [.workspaceRead])
        let script = LoopScriptModel([
            callTurn("read_file", id: "c1"),
            callTurn("read_file", id: "c2"),
            .fail,
            callTurn("read_file", id: "c3"),
            answerTurn("done"),
        ])
        let done = try await loop(rig, Windowed(base: script, window: 4096)).run(taskID: task.id)

        #expect(done.state == .completed)
        #expect(script.requests.count == 5, "no second attempt after a failure")
        #expect(script.requests[3].messages.count == 6, "the full conversation went on")
        let detail = try #require(try await rig.stores.tasks.detail(id: task.id))
        #expect(detail.steps.contains { $0.kind == .event && $0.content.hasPrefix("Couldn't compact") })
    }

    @Test func estimateTakesTheLargerOfMeasuredAndText() {
        let conversation = [
            ChatMessage(role: .system, content: String(repeating: "s", count: 300)),
            ChatMessage(role: .user, content: "hi"),
        ]
        let byText = TokenEstimate.of(conversation)
        #expect(AgentLoop.estimatedPrompt(conversation, specs: [], measured: nil) == byText)
        #expect(
            AgentLoop.estimatedPrompt(conversation, specs: [], measured: (1, 5000)) == 5000
                + TokenEstimate.of([conversation[1]])
        )
        #expect(
            AgentLoop.estimatedPrompt(conversation, specs: [], measured: (2, 3)) == byText,
            "a cached prompt reports little"
        )
    }
}
