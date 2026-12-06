import Foundation
import MinionsCore
import Synchronization
import Testing

@testable import MinionsEngine

// turn-tokens (D-096): a turn's output limit follows the model's window, and a turn that spends
// its whole limit thinking gets one bigger try instead of failing the task as "returned nothing".
@Suite struct TurnTokensTests {
    @Test func theDefaultLimitFollowsTheWindow() {
        #expect(TurnTokens.limit(window: nil) == TurnTokens.standard)
        #expect(TurnTokens.limit(window: 262_144) == TurnTokens.standard)
        #expect(TurnTokens.limit(window: 32_768) == min(TurnTokens.standard, 8192))
        #expect(TurnTokens.limit(window: 8192) == 2048)
        #expect(TurnTokens.limit(window: 2048) == TurnTokens.floor)
    }

    @Test func aRetryDoublesWithinTheRoomLeft() {
        // Room: the window less the prompt and a margin.
        #expect(TurnTokens.retryLimit(after: 8192, window: 65_536, promptTokens: 10_000) == 16_384)
        #expect(TurnTokens.retryLimit(after: 8192, window: 32_768, promptTokens: 10_000) == 16_384)
        #expect(
            TurnTokens.retryLimit(after: 8192, window: 32_768, promptTokens: 20_000) == 32_768 - 20_000
                - TurnTokens.margin,
            "the room left binds"
        )
        #expect(
            TurnTokens.retryLimit(after: 8192, window: 32_768, promptTokens: 24_000) == nil,
            "no room to grow"
        )
        #expect(TurnTokens.retryLimit(after: 8192, window: nil, promptTokens: 0) == 16_384)
        #expect(TurnTokens.retryLimit(after: 24_576, window: nil, promptTokens: 0) == TurnTokens.ceiling)
        #expect(TurnTokens.retryLimit(after: TurnTokens.ceiling, window: nil, promptTokens: 0) == nil)
    }

    @Test func ranOutOnlyWhenTheWholeLimitWentOnThinking() {
        func check(text: String = "", calls: Int = 0, reasoning: String = "hmm", tokens: Int = 100) -> Bool {
            TurnTokens.ranOutThinking(
                text: text,
                calls: calls,
                malformed: 0,
                reasoning: reasoning,
                completionTokens: tokens,
                limit: 100
            )
        }
        #expect(check())
        #expect(check(tokens: 99), "within a token")
        #expect(!check(tokens: 50), "stopped by itself: a plain empty reply")
        #expect(!check(text: "answer"))
        #expect(!check(calls: 1))
        #expect(!check(reasoning: ""))
        // 120B on a 16K llama-server slot: the context filled before the turn's own limit.
        #expect(
            TurnTokens.ranOutThinking(
                text: "",
                calls: 0,
                malformed: 0,
                reasoning: "…",
                completionTokens: 11_557,
                limit: 16_384,
                promptTokens: 4_827,
                window: 16_384
            )
        )
        #expect(
            !TurnTokens.ranOutThinking(
                text: "",
                calls: 0,
                malformed: 0,
                reasoning: "…",
                completionTokens: 2_000,
                limit: 16_384,
                promptTokens: 4_827,
                window: 16_384
            )
        )
    }

    @Test func aFullContextFailsWithTheReasonNotAsNothing() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task("review")
        // The default limit here is 4096; 14,000 prompt + 2,000 thinking fills the 16K window and
        // leaves no room to grow.
        let model = LoopScriptModel([thinking(2_000, prompt: 14_000)], window: 16_384)
        let done = try await rig.loop(model).run(taskID: task.id)
        #expect(done.state == .failed)
        #expect(done.failureReason?.hasPrefix("the model ran out of room while thinking") == true)
    }

    private func thinking(_ completion: Int, prompt: Int = 1000) -> LoopScriptTurn {
        .events([.reasoning("let me think…"), finished(prompt, completion)])
    }

    @Test func theLoopRetriesWithMoreRoomAndKeepsIt() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task("think hard")
        let reports = Mutex<[TurnReport]>([])
        let model = LoopScriptModel(
            [thinking(8192), callTurn("noop"), answerTurn("done")],
            window: 65_536
        )
        var options = AgentLoopOptions()
        options.onTurn = { report in reports.withLock { $0.append(report) } }
        let loop = AgentLoop(
            stores: rig.stores,
            model: model,
            tools: ToolRegistry([FakeTool("noop")]),
            options: options
        )
        let done = try await loop.run(taskID: task.id)

        #expect(done.state == .completed && done.finalAnswer == "done")
        #expect(model.requests.map(\.maxTokens) == [8192, 16_384, 16_384], "the bigger limit stays")
        let steps = try await rig.stores.tasks.detail(id: task.id)?.steps ?? []
        #expect(steps.contains { $0.kind == .event && $0.content.contains("16384") })
        #expect(reports.withLock { $0.map(\.ranOutThinking) } == [true, false, false])
        #expect(reports.withLock { $0.first?.completionTokens } == 8192)
    }

    @Test func withNoRoomLeftTheTaskFailsWithItsOwnReason() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task("think hard")
        let model = LoopScriptModel([thinking(8192, prompt: 24_000)], window: 32_768)
        let done = try await rig.loop(model).run(taskID: task.id)
        #expect(done.state == .failed)
        #expect(done.failureReason == "the model ran out of room while thinking (8192 tokens)")
        #expect(ProblemMiner.kind(ofFailure: done.failureReason!) == .thinkingOutOfRoom)
    }

    @Test func aProfileOrOptionLimitWinsOverTheDefault() async throws {
        let rig = try await Rig.make()
        let model = LoopScriptModel([answerTurn("a")], window: 8192)
        _ = try await rig.loop(model).run(taskID: try await rig.task().id)
        #expect(model.requests.first?.maxTokens == 2048, "a quarter of an 8K window")

        let fixed = LoopScriptModel([answerTurn("a")], window: 8192)
        let loop = AgentLoop(
            stores: rig.stores,
            model: fixed,
            tools: ToolRegistry([]),
            options: AgentLoopOptions(maxTokens: 3000)
        )
        _ = try await loop.run(taskID: try await rig.task().id)
        #expect(fixed.requests.first?.maxTokens == 3000)
    }
}

// thinking switch (D-097): a model profile can turn thinking on or off per kind of work; a
// run-wide choice (CLI/bench --no-thinking) wins; older profiles without the field still load.
@Suite struct ThinkingSwitchTests {
    @Test func theProfileChoosesUnlessTheRunDoes() {
        let off = ModelChoice(
            modelID: "m",
            profile: ModelProfile(
                model: "m",
                taskType: .general,
                version: 1,
                settings: .init(thinking: false)
            )
        )
        #expect(AgentLoop.request([], [], options: AgentLoopOptions(), choice: off).enableThinking == false)
        let runOn = AgentLoopOptions(enableThinking: true)
        #expect(AgentLoop.request([], [], options: runOn, choice: off).enableThinking == true)
        let plain = ModelChoice(modelID: "m", profile: nil)
        #expect(AgentLoop.request([], [], options: AgentLoopOptions(), choice: plain).enableThinking == nil)
    }

    @Test func olderProfilesDecodeWithoutTheField() throws {
        let old = Data(#"{"prompt":"","maxTokens":4096}"#.utf8)
        let settings = try JSONDecoder().decode(GenerationSettings.self, from: old)
        #expect(settings.thinking == nil && settings.maxTokens == 4096)
        let round = try JSONDecoder().decode(
            GenerationSettings.self,
            from: try JSONEncoder().encode(GenerationSettings(thinking: false))
        )
        #expect(round.thinking == false)
    }
}

// gguf-slot (D-098): one tool result must fit the task's window, or a small server context
// (the 120B's 16K llama-server slot) answers HTTP 400. Results are cut to a quarter of the
// window, with how to read the rest.
@Suite struct ToolResultCapTests {
    @Test func theCapFollowsTheWindow() {
        #expect(ToolResultCap.bytes(window: nil) == AgentLoop.maxToolResultBytes)
        #expect(ToolResultCap.bytes(window: 262_144) == AgentLoop.maxToolResultBytes)
        #expect(ToolResultCap.bytes(window: 32_768) == 24_576)
        #expect(ToolResultCap.bytes(window: 16_384) == 12_288)
        #expect(ToolResultCap.bytes(window: 2_048) == ToolResultCap.floor)
    }

    @Test func aCutResultSaysHowToReadTheRest() {
        let text = String(repeating: "é", count: 10_000)  // 20,000 bytes, two-byte characters
        let cut = AgentLoop.cap(text, limit: 12_288)
        #expect(cut.utf8.count < 12_288 + 400)
        #expect(cut.contains("12288 of 20000 bytes") || cut.contains("12287 of 20000 bytes"))
        #expect(cut.contains("offset"))
        #expect(AgentLoop.cap("short", limit: 12_288) == "short")
    }

    @Test func theLoopCutsToTheTasksWindow() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task("read it")
        let big = FakeTool("read_file", outcome: .result(String(repeating: "x", count: 40_000)))
        let model = LoopScriptModel([callTurn("read_file"), answerTurn("ok")], window: 16_384)
        let loop = AgentLoop(stores: rig.stores, model: model, tools: ToolRegistry([big]))
        _ = try await loop.run(taskID: task.id)
        let result = try #require(
            try await rig.stores.tasks.detail(id: task.id)?.steps.first { $0.kind == .toolResult }
        )
        #expect(result.content.utf8.count < 12_288 + 400)
        let sent = try #require(model.requests.last?.messages.last { $0.role == .tool })
        #expect(sent.content.utf8.count < 12_288 + 400)
    }
}
