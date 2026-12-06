import Foundation
import MinionsCore
import MinionsEngine
import Testing

// RT-008 (D-079): compaction leaves headroom: 16K by default, scaled down for small windows.

@Suite struct ContextBudgetTests {
    @Test func defaultReserveIs16KAndTheModelsWindowIsUsedWhole() {
        let b = ContextBudget(modelWindow: 262_144, turnTokens: 2048)
        #expect(b.window == 262_144)
        #expect(b.reserve == 16_384)
        #expect(b.threshold == 262_144 - 16_384 - 2048)
        #expect(!b.needsCompaction(estimatedPrompt: b.threshold))
        #expect(b.needsCompaction(estimatedPrompt: b.threshold + 1))
    }

    @Test func theSmallestLimitWins() {
        // D-081: model limit (the user's per-model setting, already within the model's own window),
        // the agent's own limit, and the command line's override.
        #expect(ContextBudget.effectiveWindow(model: 262_144, agent: nil, override: nil) == 262_144)
        #expect(ContextBudget.effectiveWindow(model: 262_144, agent: 32_768, override: nil) == 32_768)
        #expect(ContextBudget.effectiveWindow(model: 16_384, agent: 65_536, override: nil) == 16_384)
        #expect(ContextBudget.effectiveWindow(model: 262_144, agent: 65_536, override: 8192) == 8192)
        #expect(
            ContextBudget.effectiveWindow(model: 32_768, agent: 0, override: -1) == 32_768,
            "nonsense ignored"
        )
    }

    @Test func aCapBoundsTheWindow() {
        let b = ContextBudget(modelWindow: 262_144, cap: 65_536, turnTokens: 2048)
        #expect(b.window == 65_536)
        #expect(b.threshold == 65_536 - 16_384 - 2048)
    }

    @Test func smallWindowsScaleTheReserveDown() {
        // llama-server's 16K slot: a fixed 16K reserve would compact before the first turn.
        let b = ContextBudget(modelWindow: 16_384, turnTokens: 2048)
        #expect(b.window == 16_384)
        #expect(b.reserve == 4096)
        #expect(b.threshold == 16_384 - 4096 - 2048)
        #expect(b.summaryMaxTokens == 2048)
    }

    @Test func aModelWindowBelowTheCapIsUsedAsIs() {
        let b = ContextBudget(modelWindow: 32_768, cap: 131_072, reserve: 16_384, turnTokens: 4096)
        #expect(b.window == 32_768)
        #expect(b.reserve == 8192)
        #expect(b.threshold == 32_768 - 8192 - 4096)
    }

    @Test func summaryBudgetIsHalfTheReserveUpTo4K() {
        #expect(ContextBudget(modelWindow: 262_144, turnTokens: 2048).summaryMaxTokens == 4096)
        #expect(ContextBudget(modelWindow: 8192, turnTokens: 1024).summaryMaxTokens == 1024)
    }

    @Test func nonsenseInputsStayUsable() {
        let b = ContextBudget(modelWindow: 0, cap: -5, reserve: -1, turnTokens: -1)
        #expect(b.window >= 2048)
        #expect(b.reserve >= 0)
        #expect(b.threshold > 0)
    }
}

@Suite struct ModelContextWindowTests {
    @Test func readsTopLevelOrTextConfig() {
        #expect(ModelContextWindow.from(config: Data(#"{"max_position_embeddings": 32768}"#.utf8)) == 32768)
        let vlm = #"{"model_type":"qwen3_5","text_config":{"max_position_embeddings":262144}}"#
        #expect(ModelContextWindow.from(config: Data(vlm.utf8)) == 262_144)
        #expect(ModelContextWindow.from(config: Data(#"{"max_seq_len": 4096}"#.utf8)) == 4096)
    }

    @Test func refusesMissingOrImpossibleValues() {
        #expect(ModelContextWindow.from(config: Data("{}".utf8)) == nil)
        #expect(ModelContextWindow.from(config: Data("not json".utf8)) == nil)
        #expect(ModelContextWindow.from(config: Data(#"{"max_position_embeddings": -1}"#.utf8)) == nil)
        #expect(ModelContextWindow.from(config: Data(#"{"max_position_embeddings": 1e12}"#.utf8)) == nil)
        #expect(ModelContextWindow.from(config: Data(#"{"max_position_embeddings": "big"}"#.utf8)) == nil)
    }
}

@Suite struct ConversationCompactorTests {
    private func call(_ id: String) -> ChatMessage {
        ChatMessage(
            role: .assistant,
            content: "",
            toolCalls: [ToolCall(id: id, name: "read_file", argumentsJSON: #"{"path":"a.txt"}"#)]
        )
    }

    private func result(_ id: String, _ size: Int = 3000) -> ChatMessage {
        ChatMessage(role: .tool, content: String(repeating: "x", count: size), toolCallID: id)
    }

    private var long: [ChatMessage] {
        var m = [
            ChatMessage(role: .system, content: "You are Scout."),
            ChatMessage(role: .user, content: "Summarise the files."),
        ]
        for i in 0..<10 { m += [call("c\(i)"), result("c\(i)")] }
        return m
    }

    @Test func keepsSystemRequestAndARecentTail() throws {
        let plan = try #require(ConversationCompactor.plan(long, tailTokens: 1500))
        #expect(plan.head.map(\.role) == [.system, .user])
        #expect(plan.head[1].content == "Summarise the files.")
        #expect(!plan.tail.isEmpty)
        #expect(plan.head.count + plan.folded.count + plan.tail.count == long.count)
        #expect(plan.folded.count >= 2)
    }

    @Test func neverSplitsACallFromItsResult() throws {
        for tail in [10, 500, 1000, 1500, 2500, 6000] {
            guard let plan = ConversationCompactor.plan(long, tailTokens: tail) else { continue }
            #expect(plan.tail.first?.role != .tool, "tail \(tail) starts with an orphaned result")
            #expect(plan.folded.last?.role == .tool, "tail \(tail) folds a call without its result")
        }
    }

    @Test func alwaysKeepsTheLastStepEvenWhenItIsBig() throws {
        var m = long
        m += [call("big"), result("big", 60_000)]
        let plan = try #require(ConversationCompactor.plan(m, tailTokens: 100))
        #expect(plan.tail.map(\.role) == [.assistant, .tool])
        #expect(plan.tail.last?.toolCallID == "big")
    }

    @Test func nothingWorthFoldingGivesNoPlan() {
        let short = Array(long.prefix(4))
        #expect(ConversationCompactor.plan(short, tailTokens: 100) == nil)
        #expect(ConversationCompactor.plan(long, tailTokens: 1_000_000) == nil)
    }

    @Test func compactedConversationIsHeadSummaryTail() throws {
        let plan = try #require(ConversationCompactor.plan(long, tailTokens: 1500))
        let out = ConversationCompactor.compacted(plan, summary: "Read a.txt ten times.")
        #expect(out.prefix(2) == plan.head[...])
        #expect(out[2].role == .user)
        #expect(out[2].content.contains("Read a.txt ten times."))
        #expect(out[2].content.contains(ConversationCompactor.summaryHeading))
        #expect(out[2].content.hasSuffix(ConversationCompactor.carryOnLine))
        #expect(Array(out.suffix(plan.tail.count)) == plan.tail)
        #expect(TokenEstimate.of(out) < TokenEstimate.of(long))
    }

    @Test func summaryRequestCarriesTheTranscriptWithoutToolsOrThinking() throws {
        let plan = try #require(ConversationCompactor.plan(long, tailTokens: 1500))
        let r = ConversationCompactor.summaryRequest(
            plan,
            maxTokens: 2048,
            inputTokens: 100_000,
            modelID: "m"
        )
        #expect(r.tools.isEmpty)
        #expect(r.enableThinking == false)
        #expect(r.maxTokens == 2048)
        #expect(r.modelID == "m")
        #expect(r.messages.first?.role == .system)
        let body = try #require(r.messages.last?.content)
        #expect(body.contains("Summarise the files."))
        #expect(body.contains("read_file"))
        #expect(r.messages.allSatisfy { $0.toolCalls.isEmpty && $0.images.isEmpty })
    }

    @Test func transcriptIsTrimmedToFitTheSummariser() throws {
        var m = long
        m.insert(contentsOf: [call("huge"), result("huge", 200_000)], at: 2)
        let plan = try #require(ConversationCompactor.plan(m, tailTokens: 1500))
        let r = ConversationCompactor.summaryRequest(plan, maxTokens: 1024, inputTokens: 6000, modelID: nil)
        #expect(TokenEstimate.of(r.messages) <= 6000 + 64)
        #expect(r.messages.last?.content.contains("[…") == true)
    }

    @Test func estimateIsConservative() {
        // About 3 bytes a token: above what Qwen-style tokenizers give for English (~4).
        #expect(TokenEstimate.of("abcdefghijkl") == 4)
        #expect(TokenEstimate.of([ChatMessage(role: .user, content: "")]) > 0)
    }
}

// User, 28 Nov (D-083): a model's limit is 32K unless the user chose one; GGUF slots (16K) and
// smaller windows stay as they are; a chosen limit can raise it up to the model's own window.
@Suite struct ModelContextLimitTests {
    @Test func thirtyTwoKUnlessChosen() {
        #expect(ContextBudget.modelLimit(native: 262_144, chosen: nil) == 32_768)
        #expect(ContextBudget.modelLimit(native: 16_384, chosen: nil) == 16_384)
        #expect(ContextBudget.modelLimit(native: nil, chosen: nil) == 32_768)
        #expect(ContextBudget.modelLimit(native: 262_144, chosen: 262_144) == 262_144)
        #expect(ContextBudget.modelLimit(native: 262_144, chosen: 131_072) == 131_072)
        #expect(ContextBudget.modelLimit(native: 16_384, chosen: 65_536) == 16_384, "never past the window")
        #expect(ContextBudget.modelLimit(native: nil, chosen: 65_536) == 65_536)
        #expect(ContextBudget.modelLimit(native: 262_144, chosen: 0) == 32_768, "nonsense: the default")
    }
}
