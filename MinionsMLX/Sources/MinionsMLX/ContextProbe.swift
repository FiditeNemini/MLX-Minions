import Foundation
import MLX
import MinionsCore
import MinionsEngine

/// RT-004 / D-081: what a long context costs on one model. Prefill time (cold: no prompt cache),
/// decode speed at that length, peak GPU memory, and a recall check (a code placed early in
/// filler, asked for at the end). `minions-mlx check-context`.
public struct ContextProbe: Sendable {
    public struct Result: Sendable {
        public var target: Int
        public var promptTokens: Int
        public var prefillSeconds: Double
        public var decodeTokens: Int
        public var decodeSeconds: Double
        public var peakBytes: Int
        public var recalled: Bool
        public var answer: String
        /// The whole first turn by the wall clock (with a prompt cache on, prefill runs in chunks
        /// before the library's own timer starts, so `prefillSeconds` is too small then).
        public var wallSeconds: Double
        /// D-084, with `followUp`: the next turn by the wall clock and how many tokens it took from
        /// the prompt cache (0: it read everything again).
        public var followUpPrefillSeconds: Double?
        public var followUpReusedTokens: Int?

        public var prefillRate: Double { Double(promptTokens) / max(prefillSeconds, 0.001) }
        public var decodeRate: Double { Double(decodeTokens) / max(decodeSeconds, 0.001) }
    }

    static let code = "7351-QX"

    public init() {}

    /// About `tokens` of prompt: numbered filler notes, the code at 5% of the way in, the question
    /// last. This filler (many numbers) runs near 3.1 characters a token on Qwen3.5 (measured:
    /// 4 chars gave 41K tokens for 32K); the real count comes back in `Result`.
    static func prompt(tokens: Int) -> String {
        let target = max(400, tokens - 300) * 31 / 10
        var text = ""
        var note = 0
        var placed = false
        while text.utf8.count < target {
            if !placed && text.utf8.count >= target / 20 {
                text += "Important: the vault code is \(code). Remember it.\n"
                placed = true
            }
            note += 1
            text +=
                "Note \(note): shipment \(note * 37 % 9973) of \(note % 61 + 3) boxes reached depot "
                + "\(note % 17 + 1) on schedule, and nothing unusual was recorded.\n"
        }
        return text
            + "\nQuestion: what is the vault code mentioned near the start? Give the code, then write "
            + "the numbers from one to forty in words, separated by commas."
    }

    public func run(model: MLXChatModel, tokens: Int, followUp: Bool = false) async throws -> Result {
        MLX.Memory.clearCache()
        MLX.Memory.peakMemory = 0
        let question = ChatMessage(role: .user, content: Self.prompt(tokens: tokens))
        let request = GenerationRequest(
            messages: [question],
            maxTokens: 200,
            temperature: 0,
            enableThinking: false
        )
        var answer = ""
        var stats = GenerationStats(promptTokens: 0, completionTokens: 0)
        let clock = ContinuousClock()
        let start = clock.now
        for try await event in model.generate(request) {
            switch event {
            case .text(let piece): answer += piece
            case .finished(let s): stats = s
            default: break
            }
        }
        let wall = clock.now - start
        let wallSeconds = Double(wall.components.seconds) + Double(wall.components.attoseconds) / 1e18
        let peak = MLX.Memory.peakMemory
        var followUpSeconds: Double?
        var reused: Int?
        if followUp {
            // The next turn of the same conversation, as an agent's next step would be.
            let before = model.promptCacheStats.reusedTokens
            let next = GenerationRequest(
                messages: [
                    question, ChatMessage(role: .assistant, content: answer),
                    ChatMessage(role: .user, content: "Repeat just the vault code."),
                ],
                maxTokens: 16,
                temperature: 0,
                enableThinking: false
            )
            let nextStart = clock.now
            for try await _ in model.generate(next) {}
            let took = clock.now - nextStart
            followUpSeconds = Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18
            reused = model.promptCacheStats.reusedTokens - before
        }
        MLX.Memory.clearCache()
        return Result(
            target: tokens,
            promptTokens: stats.promptTokens,
            prefillSeconds: stats.promptSeconds ?? wallSeconds,
            decodeTokens: stats.completionTokens,
            decodeSeconds: stats.decodeSeconds ?? 0,
            peakBytes: peak,
            recalled: answer.contains(Self.code),
            answer: String(answer.prefix(80)),
            wallSeconds: wallSeconds,
            followUpPrefillSeconds: followUpSeconds,
            followUpReusedTokens: reused
        )
    }
}
