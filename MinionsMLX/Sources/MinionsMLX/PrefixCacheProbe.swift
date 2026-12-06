import Foundation
import MLX
import MLXLMCommon
import MinionsCore
import MinionsEngine

/// Spike (board prefix-cache, from omlx-eval): how much time-to-first-token an agent turn would
/// save if the KV cache of what the previous turn already processed were kept, in memory or on
/// disk. Measurement only: nothing here is used by tasks.
///
/// A synthetic agent run with the real tool list: system prompt, request, then `turns` rounds of
/// assistant tool call + tool result. Each turn's prompt is rendered by the model's own chat
/// template (as `MLXChatModel` does), and compared with the previous turn's prompt token by token.
/// For each turn:
/// - cold: prefill the whole prompt and produce the first token (what tasks do today);
/// - warm: a cache already holding the common prefix with the previous turn's prompt; prefill only
///   the rest (the best case for keeping a snapshot of the previous turn's prompt);
/// - disk: the same prefix cache saved with `savePromptCache`, loaded with `loadPromptCache`, then
///   the rest prefilled (load time included).
/// Greedy first tokens are compared, so a wrong reuse shows as a mismatch.
public struct PrefixCacheProbe: Sendable {
    public struct Turn: Sendable {
        public var turn: Int
        public var promptTokens: Int
        /// Tokens shared with the previous turn's full prompt (for turn 1: with another task's
        /// first prompt, i.e. the system prompt and tools every task of the agent shares).
        public var sharedPrefix: Int
        /// The previous prompt is an exact prefix of this one.
        public var appendOnly: Bool
        public var cold: Double
        public var warm: Double
        public var diskLoad: Double
        public var disk: Double
        public var cacheBytes: Int
        public var sameFirstToken: Bool
    }

    public var turns: Int
    public var toolResultBytes: Int

    public init(turns: Int = 6, toolResultBytes: Int = 3_000) {
        self.turns = max(1, turns)
        self.toolResultBytes = max(100, toolResultBytes)
    }

    static let system =
        "You are a careful assistant. Be brief.\n\nUse the provided tools when they help, calling them by exact "
        + "name with JSON arguments. When you have the answer, reply in plain text without calling a tool. If a "
        + "tool for asking the user is offered, use it when you need input only they can give.\n\nYou have an "
        + "offline Linux sandbox holding a private copy of the workspace's text files. Look at files there with "
        + "run_command (for example `ls -R` or `cat name`), create or replace them with write_file, and run code "
        + "with run_command to check your work."

    /// Deterministic text that looks like command output: file listings and source lines.
    static func toolOutput(turn: Int, bytes: Int) -> String {
        var lines: [String] = []
        var size = 0
        var i = 0
        while size < bytes {
            let line =
                i % 3 == 0
                ? "-rw-r--r--  1 agent  staff  \(1000 + (i * 37 + turn * 11) % 9000)  src/module\(turn)_\(i).swift"
                : "    let value\(i) = compute(\(i), turn: \(turn)) // step \(i) of the build in turn \(turn)"
            lines.append(line)
            size += line.utf8.count + 1
            i += 1
        }
        return lines.joined(separator: "\n")
    }

    /// The conversation as the model sees it before turn `n` (1-based): turn 1 is just the request.
    static func conversation(request: String, before n: Int, toolResultBytes: Int) -> [ChatMessage] {
        var messages = [
            ChatMessage(role: .system, content: system), ChatMessage(role: .user, content: request),
        ]
        for k in 1..<max(1, n) {
            let call = MinionsCore.ToolCall(
                id: "call_\(k)",
                name: "run_command",
                argumentsJSON: #"{"command":"ls -la src && cat src/module\#(k)_0.swift"}"#
            )
            messages.append(ChatMessage(role: .assistant, content: "", toolCalls: [call]))
            messages.append(
                ChatMessage(
                    role: .tool,
                    content: toolOutput(turn: k, bytes: toolResultBytes),
                    toolCallID: call.id
                )
            )
        }
        return messages
    }

    public func run(model: MLXChatModel, scratch: URL, log: @Sendable (String) -> Void) async throws -> [Turn]
    {
        let container = try await model.modelContainer()
        let tools = try BuiltinTools.all.map(ModelSlot.toolSchema)
        let request = "Find why the build fails in src/ and fix it. Run the tests to check."

        func render(_ messages: [ChatMessage]) async throws -> [Int] {
            let input = UserInput(chat: messages.map(ModelSlot.chatMessage), tools: tools)
            let prepared = try await container.prepare(input: input)
            return prepared.text.tokens.asArray(Int.self)
        }

        // Another task of the same agent: its first prompt differs only in the request.
        let other = try await render(
            Self.conversation(
                request: "Summarise what the scripts in tools/ do.",
                before: 1,
                toolResultBytes: 0
            )
        )
        var previous = other
        var results: [Turn] = []
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)

        // Warm-up: the first prefill compiles kernels; keep it out of the numbers.
        _ = try await Self.measure(container, tokens: Array(other.prefix(64)), prefix: 0, file: nil)

        for n in 1...turns {
            let tokens = try await render(
                Self.conversation(request: request, before: n, toolResultBytes: toolResultBytes)
            )
            let shared = zip(previous, tokens).prefix { $0 == $1 }.count
            if ProcessInfo.processInfo.environment["MINIONS_PROBE_DEBUG"] != nil, n > 1 {
                let tail = Array(previous.suffix(9))
                let next = Array(tokens[(previous.count - 9)..<min(tokens.count, previous.count + 3)])
                let decode: ([Int]) async -> String = { ids in
                    await container.perform { context in
                        ids.map { context.tokenizer.decode(tokenIds: [$0]).debugDescription }.joined(
                            separator: " "
                        )
                    }
                }
                log("  previous tail: \(tail) \(await decode(tail))")
                log("  this prompt:   \(next) \(await decode(next))")
            }
            let appendOnly = shared == previous.count
            let file = scratch.appendingPathComponent("turn\(n).safetensors")
            let m = try await Self.measure(
                container,
                tokens: tokens,
                prefix: min(shared, tokens.count - 1),
                file: file
            )
            let result = Turn(
                turn: n,
                promptTokens: tokens.count,
                sharedPrefix: shared,
                appendOnly: appendOnly,
                cold: m.cold,
                warm: m.warm,
                diskLoad: m.diskLoad,
                disk: m.disk,
                cacheBytes: m.bytes,
                sameFirstToken: m.same
            )
            log(Self.describe(result))
            results.append(result)
            previous = tokens
            try? FileManager.default.removeItem(at: file)
        }
        return results
    }

    static func describe(_ t: Turn) -> String {
        String(
            format:
                "turn %d: %5d tokens, shared %5d%@ | cold %6.0f ms, warm %6.0f ms, disk %6.0f ms (load %4.0f ms, %.1f MB) %@",
            t.turn,
            t.promptTokens,
            t.sharedPrefix,
            t.appendOnly ? " (append-only)" : "",
            t.cold * 1000,
            t.warm * 1000,
            t.disk * 1000,
            t.diskLoad * 1000,
            Double(t.cacheBytes) / 1_048_576,
            t.sameFirstToken ? "same first token" : "FIRST TOKEN DIFFERS"
        )
    }

    private struct Measurement: Sendable {
        var cold: Double
        var warm: Double
        var diskLoad: Double
        var disk: Double
        var bytes: Int
        var same: Bool
    }

    /// Cold prefill of `tokens`; then a cache holding `tokens[..<prefix]` and a prefill of the
    /// rest; then the same through a file. Each ends at the first generated token (greedy).
    private static func measure(_ container: ModelContainer, tokens: [Int], prefix: Int, file: URL?)
        async throws
        -> Measurement
    {
        try await container.perform { context in
            let parameters = GenerateParameters(maxTokens: 1, temperature: 0)
            func first(_ input: [Int], cache: [KVCache]?) throws -> (Int?, Double) {
                let start = Date()
                var iterator = try TokenIterator(
                    input: LMInput(tokens: MLXArray(input)),
                    model: context.model,
                    cache: cache,
                    parameters: parameters
                )
                let token = iterator.next()
                return (token, Date().timeIntervalSince(start))
            }

            MLX.GPU.clearCache()
            let (coldToken, cold) = try first(tokens, cache: nil)
            guard prefix > 0, let file else {
                return Measurement(cold: cold, warm: cold, diskLoad: 0, disk: cold, bytes: 0, same: true)
            }

            // The prefix, prefilled in chunks (not timed: the previous turn already did this work).
            let cache = try makePromptCache(model: context.model, parameters: parameters)
            var at = 0
            while at < prefix {
                let end = min(prefix, at + 256)
                let logits = context.model(MLXArray(Array(tokens[at..<end]))[.newAxis], cache: cache)
                eval(logits)
                at = end
            }
            try savePromptCache(url: file, cache: cache)
            let bytes = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0

            let (warmToken, warm) = try first(Array(tokens[prefix...]), cache: cache)

            MLX.GPU.clearCache()
            let loadStart = Date()
            let (loaded, _) = try loadPromptCache(url: file)
            let diskLoad = Date().timeIntervalSince(loadStart)
            let (diskToken, suffix) = try first(Array(tokens[prefix...]), cache: loaded)
            return Measurement(
                cold: cold,
                warm: warm,
                diskLoad: diskLoad,
                disk: diskLoad + suffix,
                bytes: bytes,
                same: coldToken == warmToken && coldToken == diskToken
            )
        }
    }
}

extension MLXChatModel {
    /// The loaded container (spikes and probes only; tasks go through `generate`).
    func modelContainer() async throws -> ModelContainer { try await slot.container() }
}

// MARK: - Parity through the real generation path (D-068)

extension PrefixCacheProbe {
    public struct ParityTurn: Sendable {
        public var label: String
        public var coldFirst: Double
        public var cachedFirst: Double
        public var same: Bool
        /// The cache path with nothing kept (our chunked prefill, no reuse) agreed with cached.
        public var sameAsFresh: Bool
        /// …and with cold (the library's own prefill).
        public var freshSameAsCold: Bool
        public var output: String
    }

    /// Runs the same agent conversation through `MLXChatModel.generate` (greedy, `tokens` per
    /// turn) with the prompt cache off and then on, turn by turn, then the first turn of a second
    /// task of the same agent (which starts from the agent's kept prefix). Compares the whole
    /// output (text, reasoning, tool calls) and the time to the first event.
    public func parity(model: MLXChatModel, tokens: Int, budget: Int, log: @Sendable (String) -> Void)
        async throws
        -> [ParityTurn]
    {
        let request = "Find why the build fails in src/ and fix it. Run the tests to check."
        var prompts: [(String, [ChatMessage])] = (1...turns).map {
            (
                "task A turn \($0)",
                Self.conversation(request: request, before: $0, toolResultBytes: toolResultBytes)
            )
        }
        prompts.append(
            (
                "task B turn 1",
                Self.conversation(
                    request: "Summarise what the scripts in tools/ do.",
                    before: 1,
                    toolResultBytes: 0
                )
            )
        )

        func run(_ messages: [ChatMessage]) async throws -> (String, Double) {
            let start = Date()
            var first: Double?
            var out = ""
            let request = GenerationRequest(
                messages: messages,
                tools: BuiltinTools.all,
                maxTokens: tokens,
                temperature: 0
            )
            for try await event in model.generate(request) {
                switch event {
                case .text(let t): out += t
                case .reasoning(let t): out += "<r>" + t
                case .toolCall(let c): out += "<call \(c.name) \(c.argumentsJSON)>"
                case .malformedToolCall(let reason): out += "<malformed \(reason)>"
                case .waitingForModel, .finished: continue
                }
                if first == nil { first = Date().timeIntervalSince(start) }
            }
            return (out, first ?? Date().timeIntervalSince(start))
        }

        // Warm-up, then cold with nothing kept.
        model.setPromptCacheBytes(0)
        _ = try await run([ChatMessage(role: .user, content: "Reply with OK.")])
        var cold: [(String, Double)] = []
        for (_, messages) in prompts { cold.append(try await run(messages)) }

        // Fresh: the cache path, emptied before each prompt (chunked prefill, nothing reused).
        model.setPromptCacheBytes(budget)
        var fresh: [String] = []
        for (_, messages) in prompts {
            model.clearPromptCache()
            fresh.append(try await run(messages).0)
        }
        model.clearPromptCache()
        var results: [ParityTurn] = []
        for (i, (label, messages)) in prompts.enumerated() {
            let (out, first) = try await run(messages)
            let turn = ParityTurn(
                label: label,
                coldFirst: cold[i].1,
                cachedFirst: first,
                same: out == cold[i].0,
                sameAsFresh: out == fresh[i],
                freshSameAsCold: fresh[i] == cold[i].0,
                output: out
            )
            log(
                String(
                    format:
                        "%@: first output cold %5.0f ms, cached %5.0f ms | cached=cold %@, cached=fresh %@, fresh=cold %@",
                    label,
                    turn.coldFirst * 1000,
                    turn.cachedFirst * 1000,
                    turn.same ? "yes" : "NO",
                    turn.sameAsFresh ? "yes" : "NO",
                    turn.freshSameAsCold ? "yes" : "NO"
                )
            )
            if !turn.same {
                let common = zip(cold[i].0, out).prefix { $0 == $1 }.count
                log("  cached and cold agree for the first \(common) characters")
            }
            results.append(turn)
        }
        let stats = model.promptCacheStats
        log(
            "prompt cache: \(stats.hits) of \(stats.prompts) prompts reused \(stats.reusedTokens) of \(stats.promptTokens) tokens"
        )
        return results
    }
}
