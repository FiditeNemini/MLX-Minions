import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXVLM

/// TRIAL (D-038, branch `trial/batching`): upstream's `BatchTokenIterator` (mlx-swift-lm PRs
/// #773…#785, merged locally onto a390d50) against the stock one-at-a-time path, on one load of a
/// text model. Greedy; the same chat-templated prompts both ways. Reports combined tokens per
/// second (wall time includes prefill) and how many batched answers match one at a time.
public enum BatchCheck {
    public struct Round: Sendable {
        public var label: String
        public var seconds: Double
        public var tokens: Int
        public var answers: [String]
        public var tokensPerSecond: Double { seconds > 0 ? Double(tokens) / seconds : 0 }
    }

    public static let prompts = [
        "List ten prime numbers and one fact about each.",
        "Explain how a hash table works, step by step.",
        "Describe the water cycle in detail.",
        "Write a short story about a lighthouse keeper.",
    ]

    public static func run(
        model folder: URL,
        sizes: [Int],
        maxTokens: Int,
        vlm: Bool = false,
        context: String? = nil,
        same: Bool = false,
        log: @Sendable (String) -> Void
    ) async throws -> [Round] {
        await ModelTypes.register()
        log("loading \(folder.lastPathComponent) (\(vlm ? "MLXVLM: our forward" : "MLXLLM, text only"))…")
        let container =
            vlm
            ? try await VLMModelFactory.shared.loadContainer(from: folder, using: CompatTokenizerLoader())
            : try await LLMModelFactory.shared.loadContainer(from: folder, using: CompatTokenizerLoader())
        let largest = sizes.max() ?? 1
        var tokenized: [[Int]] = []
        for i in 0..<largest {
            let input = UserInput(
                chat: [.user((context.map { $0 + "\n\n" } ?? "") + prompts[same ? 0 : i % prompts.count])],
                additionalContext: ["enable_thinking": false]
            )
            let prepared = try await container.prepare(input: input)
            tokenized.append(prepared.text.tokens.asArray(Int.self))
        }
        log("prompt tokens: \(tokenized.map(\.count))")
        let parameters = GenerateParameters(maxTokens: maxTokens, temperature: 0)

        // Warm-up (compiles kernels for both paths).
        _ = try await stock(container, tokenized[0], GenerateParameters(maxTokens: 8, temperature: 0))
        _ = try await batched(container, [tokenized[0], tokenized[0]], 8)

        var rounds: [Round] = []
        // One at a time, stock path, for the largest set (baseline answers and speed).
        var start = Date()
        var answers: [String] = []
        var count = 0
        for prompt in tokenized {
            let (text, n) = try await stock(container, prompt, parameters)
            answers.append(text)
            count += n
        }
        rounds.append(
            Round(
                label: "stock, one at a time ×\(largest)",
                seconds: Date().timeIntervalSince(start),
                tokens: count,
                answers: answers
            )
        )
        log(String(format: "stock one at a time: %d tokens, %.1f tok/s", count, rounds[0].tokensPerSecond))

        for size in sizes {
            start = Date()
            let (texts, n) = try await batched(container, Array(tokenized.prefix(size)), maxTokens)
            let round = Round(
                label: "batched ×\(size)",
                seconds: Date().timeIntervalSince(start),
                tokens: n,
                answers: texts
            )
            rounds.append(round)
            log(String(format: "batched ×%d: %d tokens, %.1f tok/s", size, n, round.tokensPerSecond))
        }
        return rounds
    }

    private static func stock(
        _ container: ModelContainer,
        _ tokens: [Int],
        _ parameters: GenerateParameters
    ) async throws -> (String, Int) {
        // Raw greedy tokens through the stock single-row iterator, decoded as the batch's are,
        // so models whose stream splits reasoning (Inkling 2) compare like for like.
        let input = LMInput(tokens: MLXArray(tokens.map(Int32.init)))
        return try await container.perform(nonSendable: input) { context, input in
            var stops = context.configuration.eosTokenIds
            if let eos = context.tokenizer.eosTokenId { stops.insert(eos) }
            for token in context.configuration.extraEOSTokens {
                if let id = context.tokenizer.convertTokenToId(token) { stops.insert(id) }
            }
            var iterator = try TokenIterator(input: input, model: context.model, parameters: parameters)
            var out: [Int] = []
            while out.count < (parameters.maxTokens ?? 256), let token = iterator.next() {
                if stops.contains(token) { break }
                out.append(token)
            }
            return (context.tokenizer.decode(tokenIds: out), out.count)
        }
    }

    private static func batched(
        _ container: ModelContainer,
        _ prompts: [[Int]],
        _ maxTokens: Int
    ) async throws -> ([String], Int) {
        try await container.perform { context in
            var stops = context.configuration.eosTokenIds
            if let eos = context.tokenizer.eosTokenId { stops.insert(eos) }
            for token in context.configuration.extraEOSTokens {
                if let id = context.tokenizer.convertTokenToId(token) { stops.insert(id) }
            }
            let rows = try batchGenerate(
                model: context.model,
                prompts: prompts,
                maxTokens: maxTokens,
                stopTokens: stops
            )
            return (rows.map { context.tokenizer.decode(tokenIds: $0) }, rows.reduce(0) { $0 + $1.count })
        }
    }
}

/// D-038 (trial): the ceiling of batching a model whose caches can't merge yet (Inkling 2):
/// one prompt prefilled once, its caches copied into `rows` identical rows (same position, so
/// the model's own kernels take them as they are), then `steps` greedy decode steps.
/// Returns combined tokens per second.
public enum UniformBatchProbe {
    public static func run(
        model folder: URL,
        rows sizes: [Int],
        steps: Int,
        prompt: String,
        log: @Sendable (String) -> Void
    ) async throws -> [(rows: Int, tokensPerSecond: Double)] {
        await ModelTypes.register()
        let container = try await VLMModelFactory.shared.loadContainer(
            from: folder,
            using: CompatTokenizerLoader()
        )
        let prepared = try await container.prepare(
            input: UserInput(chat: [.user(prompt)], additionalContext: ["enable_thinking": false])
        )
        let tokens = prepared.text.tokens.asArray(Int.self)
        log("prompt tokens: \(tokens.count)")
        return try await container.perform { context in
            let model = context.model
            let base = try model.newCache(parameters: nil)
            let input = MLXArray(tokens.map(Int32.init)).reshaped(1, -1)
            let first = model(LMInput.Text(tokens: input), cache: base, state: nil).logits
            let next = argMax(first[0..., -1, 0...], axis: -1)
            eval(next)
            var results: [(Int, Double)] = []
            for rows in sizes {
                // Copy the prefilled caches into `rows` rows, child by child.
                func widen(_ cache: KVCache) -> KVCache {
                    if let list = cache as? CacheList {
                        return CacheList(widen(list[0]), widen(list[1]))  // Inkling 2: two children
                    }
                    var copy = cache.copy()
                    let state = copy.state
                    if !state.isEmpty {
                        copy.state = state.map { repeated($0, count: rows, axis: 0) }
                    }
                    return copy
                }
                let cache = base.map(widen)
                var token = repeated(next.reshaped(1, 1), count: rows, axis: 0)
                // Warm-up step, then the timed steps.
                var logits = model(LMInput.Text(tokens: token), cache: cache, state: nil).logits
                token = argMax(logits[0..., -1, 0...], axis: -1).reshaped(rows, 1)
                eval(token)
                let start = Date()
                for _ in 0..<steps {
                    logits = model(LMInput.Text(tokens: token), cache: cache, state: nil).logits
                    token = argMax(logits[0..., -1, 0...], axis: -1).reshaped(rows, 1)
                    asyncEval(token)
                }
                eval(token)
                let seconds = Date().timeIntervalSince(start)
                let rate = Double(rows * steps) / seconds
                log(String(format: "%d rows: %.1f tok/s combined", rows, rate))
                results.append((rows, rate))
            }
            return results
        }
    }
}
