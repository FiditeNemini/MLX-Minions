import Foundation

// D-068: keep prompt caches between agent turns. This is the engine's half: which kept prefix a
// new prompt can start from, which to forget when over budget, and where in a prompt to keep one.
// It holds opaque values (the MLX layer stores KV cache snapshots) and knows nothing about MLX.
// Reuse is only ever on an exact token match, so a kept prefix can never change what a model sees.

/// Kept prompt prefixes, least recently used forgotten first, within a byte budget.
public struct PromptPrefixIndex<Value> {
    public struct Entry {
        public let tokens: [Int]
        public let value: Value
        public let bytes: Int
        fileprivate(set) var used: UInt64
    }

    public private(set) var entries: [Entry] = []
    public var budget: Int {
        didSet { _ = evict() }
    }
    private var clock: UInt64 = 0

    public init(budget: Int) { self.budget = max(0, budget) }

    public var totalBytes: Int { entries.reduce(0) { $0 + $1.bytes } }
    public var isEmpty: Bool { entries.isEmpty }

    /// The longest kept prefix of `tokens` that leaves at least one token to feed (a generation
    /// needs one), marked as used. Nil when none matches exactly.
    public mutating func longestPrefix(of tokens: [Int]) -> (length: Int, value: Value)? {
        var best: Int?
        for (i, entry) in entries.enumerated()
        where entry.tokens.count < tokens.count
            && entry.tokens.count > (best.map { entries[$0].tokens.count } ?? 0)
            && tokens.starts(with: entry.tokens)
        {
            best = i
        }
        guard let best else { return nil }
        clock += 1
        entries[best].used = clock
        return (entries[best].tokens.count, entries[best].value)
    }

    /// Whether exactly these tokens are kept.
    public func contains<C: Collection>(_ tokens: C) -> Bool where C.Element == Int {
        entries.contains { $0.tokens.count == tokens.count && $0.tokens.elementsEqual(tokens) }
    }

    /// Keeps `value` for `tokens`, replacing an entry for the same tokens, then forgets the least
    /// recently used until the total fits the budget. An entry larger than the whole budget is
    /// not kept. Returns the values forgotten (including `value` itself when it didn't fit).
    @discardableResult
    public mutating func insert(tokens: [Int], value: Value, bytes: Int) -> [Value] {
        guard !tokens.isEmpty, bytes <= budget else { return [value] }
        var dropped: [Value] = []
        if let same = entries.firstIndex(where: { $0.tokens == tokens }) {
            dropped.append(entries.remove(at: same).value)
        }
        clock += 1
        entries.append(Entry(tokens: tokens, value: value, bytes: max(0, bytes), used: clock))
        return dropped + evict()
    }

    @discardableResult
    public mutating func removeAll() -> [Value] {
        defer { entries = [] }
        return entries.map(\.value)
    }

    private mutating func evict() -> [Value] {
        var dropped: [Value] = []
        while totalBytes > budget,
            let oldest = entries.indices.min(by: { entries[$0].used < entries[$1].used })
        {
            dropped.append(entries.remove(at: oldest).value)
        }
        return dropped
    }
}

/// Where in a rendered prompt to keep a prefix. Chat templates start every message with one
/// special token (ChatML's `<|im_start|>`), and the prompt ends with the generation prompt,
/// which the next turn renders differently (it holds what the model then wrote). So the two
/// prefixes worth keeping end just before a message start:
/// - before the first message after the system message: the agent's instructions and tools,
///   shared by every task of that agent;
/// - before the generation prompt: the conversation so far, which the task's next turn extends.
public enum PromptBoundaries {
    /// `messageStarts`: positions of the message-start token in a prompt of `count` tokens.
    /// `isSeparator(position)`: whether the token there is only whitespace. Each point backs off
    /// over separators, because a template may join the newline before a message start with the
    /// one ending the previous message ("\n\n" in one render, "\n" in the next: seen on
    /// Qwen3.5, D-068). Returns ascending positions strictly inside the prompt.
    public static func points(
        count: Int,
        messageStarts: [Int],
        isSeparator: (Int) -> Bool = { _ in false }
    ) -> [Int] {
        let all = messageStarts.filter { $0 >= 0 && $0 < count }.sorted()
        guard let last = all.last, last > 0 else { return [] }
        var starts = [last]
        // A system message opens the prompt (at 0, or after a BOS token); the next start is the
        // first user message. Only when a later start (the generation prompt) follows it.
        if all[0] <= 1, all.count >= 3 { starts.append(all[1]) }
        var points: Set<Int> = []
        for start in starts {
            var point = start
            while point > 1, isSeparator(point - 1) { point -= 1 }
            if point > 0 { points.insert(point) }
        }
        return points.sorted()
    }
}
