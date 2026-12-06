import Foundation
import MinionsCore

// RT-008 (D-079): when a task's conversation nears the model's context window, the older part is
// summarised by the model and the run carries on with system + request + summary + recent steps.
// Compaction starts with headroom left (16K by default, a quarter of small windows), so the
// summariser has room to read the history and write the summary, and the model works below the
// length where long-context accuracy falls off. Stored messages are never changed.

/// How the loop compacts. The context a task works in is the smallest of its model's limit
/// (`ChatModel.contextWindow`, which carries the user's per-model setting), its agent's own limit
/// and `cap` (D-081).
public struct CompactionSettings: Sendable, Equatable, Codable {
    /// An override for every task (CLI `--context-cap`); nil leaves it to the model and agent.
    public var cap: Int?
    /// Headroom kept free below the window (scaled down to a quarter of small windows).
    public var reserve: Int

    public init(cap: Int? = nil, reserve: Int = ContextBudget.defaultReserve) {
        self.cap = cap
        self.reserve = reserve
    }
}

/// Where compaction starts for one model and one task's turn size.
public struct ContextBudget: Sendable, Equatable {
    /// The buffer kept free below the window: room for the summary call and the next turn.
    public static let defaultReserve = 16_384
    static let minimumWindow = 2048

    /// The context the task works in: the model's window, bounded by the cap.
    public let window: Int
    /// Headroom kept free: the requested reserve, at most a quarter of the window.
    public let reserve: Int
    /// The next turn's output budget, at most a quarter of the window.
    public let turnTokens: Int

    public init(modelWindow: Int, cap: Int = .max, reserve: Int = defaultReserve, turnTokens: Int) {
        window = max(Self.minimumWindow, min(modelWindow, cap))
        self.reserve = max(0, min(reserve, window / 4))
        self.turnTokens = max(0, min(turnTokens, window / 4))
    }

    /// User, 28 Nov (D-083): what a model's tasks may read when the user hasn't chosen a limit.
    /// Measured on the 9B: a cold first read takes ~48 s at 41K and ~10 min at 256K. (A larger
    /// limit raises the model's prompt cache to match, D-084.)
    public static let defaultModelLimit = 32_768

    /// D-083: the user's chosen limit (up to the model's own window), else 32K or the window if
    /// that is smaller (GGUF slots are 16K).
    public static func modelLimit(native: Int?, chosen: Int?) -> Int {
        let limit = chosen.flatMap { $0 > 0 ? $0 : nil } ?? defaultModelLimit
        return min(native ?? limit, limit)
    }

    /// D-081: the smallest of the model's limit, the agent's limit and an override; limits that
    /// aren't positive are ignored.
    public static func effectiveWindow(model: Int, agent: Int?, override: Int?) -> Int {
        [agent, override].compactMap { $0 }.filter { $0 > 0 }.reduce(model) { min($0, $1) }
    }

    /// The largest prompt that runs without compacting first.
    public var threshold: Int { window - reserve - turnTokens }

    public func needsCompaction(estimatedPrompt: Int) -> Bool { estimatedPrompt > threshold }

    /// The summary's own output budget: half the reserve, 256 to 4096 tokens.
    public var summaryMaxTokens: Int { max(256, min(4096, reserve / 2)) }

    /// Recent context kept word for word after compacting.
    public var tailTokens: Int { min(8192, window / 8) }

    /// What the summary call may read: everything below the window but its own output.
    public var summaryInputTokens: Int { max(512, window - summaryMaxTokens - 256) }
}

/// A model folder's context window from its `config.json`.
public enum ModelContextWindow {
    static let keys = ["max_position_embeddings", "max_seq_len", "n_ctx", "seq_length"]

    public static func from(config data: Data) -> Int? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
            let config = object as? [String: Any]
        else { return nil }
        if let value = first(in: config) { return value }
        if let text = config["text_config"] as? [String: Any] { return first(in: text) }
        return nil
    }

    private static func first(in config: [String: Any]) -> Int? {
        for key in keys {
            guard let number = config[key] as? NSNumber,
                CFGetTypeID(number) != CFBooleanGetTypeID(),
                let value = Int(exactly: number.doubleValue),
                (1...10_000_000).contains(value)
            else { continue }
            return value
        }
        return nil
    }
}

/// A conservative token count without the tokenizer: about 3 UTF-8 bytes a token (English runs
/// nearer 4 on Qwen-style tokenizers, so this errs towards compacting early).
public enum TokenEstimate {
    static let perMessage = 4
    static let perImage = 1024

    public static func of(_ text: String) -> Int { (text.utf8.count + 2) / 3 }

    public static func of(_ message: ChatMessage) -> Int {
        perMessage + of(message.content)
            + message.toolCalls.reduce(0) { $0 + perMessage + of($1.name) + of($1.argumentsJSON) }
            + message.images.count * perImage
    }

    public static func of(_ messages: [ChatMessage]) -> Int { messages.reduce(0) { $0 + of($1) } }

    public static func of(_ specs: [ToolSpec]) -> Int {
        specs.reduce(0) { $0 + perMessage + of($1.name) + of($1.description) + of($1.parametersJSONSchema) }
    }
}

/// What to keep, what to summarise.
public struct CompactionPlan: Sendable, Equatable {
    /// System messages and the task's request: always kept.
    public var head: [ChatMessage]
    /// The older steps the summary replaces.
    public var folded: [ChatMessage]
    /// The most recent steps, kept word for word.
    public var tail: [ChatMessage]
}

public enum ConversationCompactor {
    /// After the summary: the 4B sometimes answered the last step alone after a compaction.
    public static let carryOnLine =
        "Carry on with the task from where it stopped; the most recent steps follow."

    public static let summaryHeading =
        "Summary of the earlier work on this task (older messages were compacted to fit the model's context):"

    static let instructions =
        "You compact an AI agent's working history so it can carry on its task with less context. "
        + "Write a concise summary of the earlier work below, in plain text. Keep: what the user asked "
        + "for and any constraints; decisions made and why; facts, names, numbers, file paths and URLs "
        + "found; files read, written or changed; tool results that matter, including errors and what "
        + "was tried; what is done and what is still left to do. Leave out repetition. Do not call "
        + "tools. Do not add anything that is not in the history."

    /// Splits a conversation, or nil when fewer than two messages could be folded. A tool call
    /// and its results stay together, and the last step is always kept.
    public static func plan(_ conversation: [ChatMessage], tailTokens: Int) -> CompactionPlan? {
        var headEnd = 0
        while headEnd < conversation.count, conversation[headEnd].role == .system { headEnd += 1 }
        if headEnd < conversation.count, conversation[headEnd].role == .user { headEnd += 1 }

        // Steps: a message that isn't a tool result, with the tool results after it.
        var starts: [Int] = []
        for index in headEnd..<conversation.count where conversation[index].role != .tool || starts.isEmpty {
            starts.append(index)
        }
        guard !starts.isEmpty else { return nil }

        var tailStart = starts.removeLast()
        var kept = TokenEstimate.of(Array(conversation[tailStart...]))
        while let previous = starts.last {
            let size = TokenEstimate.of(Array(conversation[previous..<tailStart]))
            guard kept + size <= tailTokens else { break }
            kept += size
            tailStart = previous
            starts.removeLast()
        }
        guard tailStart - headEnd >= 2 else { return nil }
        return CompactionPlan(
            head: Array(conversation[..<headEnd]),
            folded: Array(conversation[headEnd..<tailStart]),
            tail: Array(conversation[tailStart...])
        )
    }

    /// The conversation the run continues with.
    public static func compacted(_ plan: CompactionPlan, summary: String) -> [ChatMessage] {
        let text = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return plan.head + [
            ChatMessage(role: .user, content: summaryHeading + "\n\n" + text + "\n\n" + carryOnLine)
        ] + plan.tail
    }

    /// The summary call: plain text in, plain text out, no tools, no thinking, at most
    /// `inputTokens` of prompt (long entries are cut in the middle to fit).
    public static func summaryRequest(
        _ plan: CompactionPlan,
        maxTokens: Int,
        inputTokens: Int,
        modelID: String?
    ) -> GenerationRequest {
        let request = plan.head.last(where: { $0.role == .user })?.content ?? ""
        let system = ChatMessage(role: .system, content: instructions)
        let lead = "The task's request:\n" + request + "\n\nThe earlier work to summarise:\n"
        let close = "\n\nWrite the summary now."
        let fixed =
            TokenEstimate.of(system) + TokenEstimate.of(ChatMessage(role: .user, content: lead + close))
        let budgetBytes = max(0, inputTokens - fixed - 16) * 3
        let user = ChatMessage(
            role: .user,
            content: lead + transcript(plan.folded, bytes: budgetBytes) + close
        )
        return GenerationRequest(
            messages: [system, user],
            tools: [],
            maxTokens: maxTokens,
            temperature: 0.3,
            enableThinking: false,
            modelID: modelID
        )
    }

    /// The folded steps as labelled text, fitted to `bytes`.
    static func transcript(_ messages: [ChatMessage], bytes: Int) -> String {
        var names: [String: String] = [:]
        var entries: [String] = []
        for message in messages {
            switch message.role {
            case .system: entries.append("[system] " + message.content)
            case .user:
                var line = "[user] " + message.content
                for image in message.images { line += "\n[image: \(image.source)]" }
                entries.append(line)
            case .assistant:
                var line = "[assistant]" + (message.content.isEmpty ? "" : " " + message.content)
                for call in message.toolCalls {
                    names[call.id] = call.name
                    line += "\n[called \(call.name) \(call.argumentsJSON)]"
                }
                entries.append(line)
            case .tool:
                let name = message.toolCallID.flatMap { names[$0] } ?? "a tool"
                entries.append("[result of \(name)] " + message.content)
            }
        }
        return fit(entries, bytes: bytes).joined(separator: "\n\n")
    }

    /// Short entries whole; the long ones share what is left, cut in the middle.
    static func fit(_ entries: [String], bytes: Int) -> [String] {
        let separators = max(0, entries.count - 1) * 2
        guard entries.reduce(separators, { $0 + $1.utf8.count }) > bytes else { return entries }
        let marker = 48
        var remaining = max(0, bytes - separators - entries.count * marker)
        var left = entries.count
        var cap = Int.max
        for size in entries.map(\.utf8.count).sorted() {
            let share = remaining / max(1, left)
            if size <= share {
                remaining -= size
                left -= 1
            } else {
                cap = share
                break
            }
        }
        return entries.map { $0.utf8.count <= cap ? $0 : cut($0, to: cap) }
    }

    static func cut(_ text: String, to bytes: Int) -> String {
        let utf8 = Array(text.utf8)
        let half = max(0, bytes / 2)
        let head = String(decoding: utf8.prefix(half), as: UTF8.self)
        let tail = String(decoding: utf8.suffix(half), as: UTF8.self)
        return head + "[… \(utf8.count - 2 * half) bytes left out …]" + tail
    }
}
