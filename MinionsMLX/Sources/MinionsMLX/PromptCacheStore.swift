import Foundation
import MLX
import MLXLMCommon
import MinionsEngine
import Synchronization
import os

private let cacheLog = Logger(subsystem: "com.willdee.minions", category: "prompt-cache")

/// D-068: prompt caches kept between agent turns, per loaded model. Each kept entry is a copy of
/// the KV cache right after prefilling an exact token prefix (`PromptPrefixIndex`); a new prompt
/// that starts with those tokens prefills only the rest. Copies go in and copies come out, so a
/// kept snapshot is never changed by a generation, and two tasks of one agent can start from the
/// same one. Forgotten least recently used first within the budget; cleared when the model unloads.
/// Measured in the prefix-cache spike: 4–5x less time to first token over an agent run.
final class PromptCacheStore: Sendable {
    /// A snapshot. `KVCache` isn't Sendable; these are only ever copied, never changed.
    private final class Snapshot: @unchecked Sendable {
        let cache: [KVCache]
        init(_ cache: [KVCache]) { self.cache = cache }
    }

    struct Stats: Sendable, Equatable {
        var prompts = 0
        var hits = 0
        var reusedTokens = 0
        var promptTokens = 0
    }

    private struct State {
        var index: PromptPrefixIndex<Snapshot>
        var stats = Stats()
    }

    private let state: Mutex<State>

    init(budget: Int) { state = Mutex(State(index: PromptPrefixIndex(budget: budget))) }

    var budget: Int { state.withLock { $0.index.budget } }
    var isEnabled: Bool { budget > 0 }
    var stats: Stats { state.withLock { $0.stats } }
    var keptBytes: Int { state.withLock { $0.index.totalBytes } }

    func setBudget(_ bytes: Int) { state.withLock { $0.index.budget = max(0, bytes) } }

    func clear() { state.withLock { _ = $0.index.removeAll() } }

    /// A copy of the longest kept prefix of `tokens`, with its length.
    private func take(for tokens: [Int]) -> (length: Int, cache: [KVCache])? {
        let hit = state.withLock { $0.index.longestPrefix(of: tokens) }
        return hit.map { ($0.length, $0.value.cache.map { $0.copy() }) }
    }

    private func contains(_ tokens: ArraySlice<Int>) -> Bool { state.withLock { $0.index.contains(tokens) } }

    private func keep(_ tokens: ArraySlice<Int>, _ cache: [KVCache]) {
        let copy = cache.map { $0.copy() }
        let bytes = copy.flatMap(\.state).reduce(0) { $0 + $1.nbytes }
        state.withLock { _ = $0.index.insert(tokens: Array(tokens), value: Snapshot(copy), bytes: bytes) }
    }

    /// Special tokens that open a chat message in the templates we know (ChatML first).
    static let messageStartTokens = ["<|im_start|>", "<start_of_turn>", "<|start_header_id|>"]

    /// Positions of the message-start token in `tokens`, or empty when the template uses none we
    /// know (then only an exact earlier prefix can be reused; nothing new is kept).
    static func messageStarts(_ tokens: [Int], tokenizer: any Tokenizer) -> [Int] {
        for text in messageStartTokens {
            guard let id = tokenizer.convertTokenToId(text), id != tokenizer.unknownTokenId else { continue }
            let positions = tokens.indices.filter { tokens[$0] == id }
            if positions.count >= 2 { return positions }
        }
        return []
    }

    /// Prepares the cache for a prompt: starts from the longest kept prefix, prefills up to each
    /// boundary worth keeping (keeping a copy there), and returns the cache with how many tokens
    /// it holds. The caller feeds `tokens[fed...]`. Nil: nothing to reuse or keep (a cold
    /// prefill, as before D-068).
    func prepare(
        _ tokens: [Int],
        context: ModelContext,
        parameters: GenerateParameters
    ) throws -> (cache: [KVCache], fed: Int)? {
        guard isEnabled, tokens.count > 1 else { return nil }
        let tokenizer = context.tokenizer
        let points = PromptBoundaries.points(
            count: tokens.count,
            messageStarts: Self.messageStarts(tokens, tokenizer: tokenizer),
            isSeparator: { position in
                let text = tokenizer.decode(tokenIds: [tokens[position]])
                return !text.isEmpty && text.allSatisfy(\.isWhitespace)
            }
        )
        // Rounded down to the prefill step, so a cached prompt is cut into the same 512-token steps
        // as a cold one: the arithmetic, and so the output, stays the same (parity check, D-068).
        let aligned = Array(Set(points.map { $0 - $0 % Self.step }.filter { $0 > 0 })).sorted()
        let hit = take(for: tokens)
        state.withLock {
            $0.stats.prompts += 1
            $0.stats.promptTokens += tokens.count
            if let hit {
                $0.stats.hits += 1
                $0.stats.reusedTokens += hit.length
            }
        }
        guard hit != nil || !aligned.isEmpty else { return nil }
        var cache = try hit?.cache ?? makePromptCache(model: context.model, parameters: parameters)
        var fed = hit?.length ?? 0
        for point in aligned where point > fed {
            Self.prefill(tokens[fed..<point], into: &cache, model: context.model)
            fed = point
            if !contains(tokens[..<point]) { keep(tokens[..<point], cache) }
        }
        cacheLog.debug(
            "prompt \(tokens.count) tokens: reused \(hit?.length ?? 0), prefilled to \(fed) before generation"
        )
        return (cache, fed)
    }

    /// mlx-swift-lm's prefill step for the generic path (PrefillParameters: 512).
    static let step = 512

    /// Feeds `tokens` into `cache` in `step`-token chunks, the way mlx-swift-lm's own prefill does
    /// (`LLMModel.prepare`: the text-input call, async evaluation of the cache per chunk, one sync
    /// at the end), so a cached prompt computes exactly what a cold one would.
    private static func prefill(
        _ tokens: ArraySlice<Int>,
        into cache: inout [KVCache],
        model: any LanguageModel
    ) {
        var at = tokens.startIndex
        var state: LMOutput.State?
        while at < tokens.endIndex {
            let end = min(tokens.endIndex, at + step)
            let input = LMInput.Text(tokens: MLXArray(Array(tokens[at..<end]))[.newAxis])
            state = model(input, cache: cache, state: state).state
            asyncEval(cache)
            at = end
        }
        eval(cache)
    }
}
