import Foundation

/// turn-tokens (D-096): how many tokens one model turn may produce (reasoning included) when
/// neither the model profile nor the caller sets it, and what happens when a thinking model
/// spends the whole limit thinking.
public enum TurnTokens {
    /// The default limit, before the window's bound.
    public static let standard = 8192
    /// Never below this, however small the window.
    public static let floor = 1024
    /// A retry never asks for more than this.
    public static let ceiling = 32_768
    /// Room kept free below the window on a retry (stop tokens, templates).
    public static let margin = 1024

    /// The default limit: `standard`, at most a quarter of the window (compaction's bound).
    public static func limit(window: Int?) -> Int {
        guard let window, window > 0 else { return standard }
        return max(floor, min(standard, window / 4))
    }

    /// The limit for one more try after a turn ran out while thinking: double, within the room
    /// the window has left after the prompt and `ceiling`. Nil when it can't grow.
    public static func retryLimit(after limit: Int, window: Int?, promptTokens: Int) -> Int? {
        var next = min(limit * 2, ceiling)
        if let window, window > 0 { next = min(next, window - max(0, promptTokens) - margin) }
        return next > limit ? next : nil
    }

    /// The turn spent its room on reasoning (no answer, no tool call): it used its whole limit
    /// (within a token), or the prompt and the output filled the context window (a server stops
    /// there, below the turn's own limit: 120B on a 16K slot, 30 Nov).
    public static func ranOutThinking(
        text: String,
        calls: Int,
        malformed: Int,
        reasoning: String,
        completionTokens: Int,
        limit: Int,
        promptTokens: Int = 0,
        window: Int? = nil
    ) -> Bool {
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, calls == 0, malformed == 0,
            !reasoning.isEmpty
        else { return false }
        if completionTokens >= limit - 1 { return true }
        guard let window, window > 0 else { return false }
        return promptTokens + completionTokens >= window - margin
    }

    /// The failure reason when there is no room left to grow (mined as `thinking_out_of_room`).
    public static func outOfRoomReason(_ limit: Int) -> String {
        "the model ran out of room while thinking (\(limit) tokens)"
    }
}

/// D-096: what one model turn produced, content-free (for the bench and `task run
/// --turn-lengths`).
public struct TurnReport: Sendable, Equatable {
    public let completionTokens: Int
    public let limit: Int
    public let ranOutThinking: Bool

    public init(completionTokens: Int, limit: Int, ranOutThinking: Bool) {
        self.completionTokens = completionTokens
        self.limit = limit
        self.ranOutThinking = ranOutThinking
    }
}

/// gguf-slot (D-098): the most one tool result may hold, so it fits the task's window with room
/// for the rest of the conversation: a quarter of the window (about 3 bytes a token), between
/// `floor` and `AgentLoop.maxToolResultBytes`.
public enum ToolResultCap {
    public static let floor = 4 * 1024

    public static func bytes(window: Int?) -> Int {
        guard let window, window > 0 else { return AgentLoop.maxToolResultBytes }
        return max(floor, min(AgentLoop.maxToolResultBytes, window / 4 * 3))
    }
}
