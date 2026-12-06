import MinionsEngine
import Testing

// D-068: kept prompt prefixes, exact matches only, least recently used forgotten first.
@Suite struct PromptPrefixIndexTests {
    @Test func picksTheLongestExactPrefixAndLeavesATokenToFeed() {
        var index = PromptPrefixIndex<String>(budget: 1_000)
        index.insert(tokens: [1, 2], value: "agent", bytes: 10)
        index.insert(tokens: [1, 2, 3, 4], value: "turn", bytes: 10)
        index.insert(tokens: [1, 9, 9], value: "other", bytes: 10)

        #expect(index.longestPrefix(of: [1, 2, 3, 4, 5])?.value == "turn")
        #expect(index.longestPrefix(of: [1, 2, 3, 4, 5])?.length == 4)
        #expect(index.longestPrefix(of: [1, 2, 7])?.value == "agent")
        // The whole prompt kept: something must still be fed, so the shorter one is used.
        #expect(index.longestPrefix(of: [1, 2, 3, 4])?.value == "agent")
        #expect(index.longestPrefix(of: [2, 1, 3]) == nil)
        #expect(index.longestPrefix(of: [1]) == nil)
        #expect(index.contains([1, 2]) && !index.contains([1, 2, 3]))
    }

    @Test func forgetsTheLeastRecentlyUsedWhenOverBudget() {
        var index = PromptPrefixIndex<String>(budget: 30)
        index.insert(tokens: [1], value: "a", bytes: 10)
        index.insert(tokens: [2], value: "b", bytes: 10)
        index.insert(tokens: [3], value: "c", bytes: 10)
        _ = index.longestPrefix(of: [1, 0])  // "a" used: "b" is now the oldest
        let dropped = index.insert(tokens: [4], value: "d", bytes: 10)
        #expect(dropped == ["b"])
        #expect(index.totalBytes == 30)
        #expect(index.insert(tokens: [5], value: "huge", bytes: 31) == ["huge"])
        #expect(index.contains([1]) && index.contains([3]) && index.contains([4]))

        index.budget = 10
        #expect(index.entries.count == 1 && index.contains([4]))
        #expect(index.removeAll() == ["d"])
        #expect(index.isEmpty)
    }

    @Test func replacingTheSameTokensKeepsOneEntry() {
        var index = PromptPrefixIndex<Int>(budget: 100)
        index.insert(tokens: [1, 2], value: 1, bytes: 10)
        #expect(index.insert(tokens: [1, 2], value: 2, bytes: 10) == [1])
        #expect(index.entries.count == 1 && index.longestPrefix(of: [1, 2, 3])?.value == 2)
    }

    @Test func boundariesAreTheAgentPrefixAndTheConversationSoFar() {
        // system at 0, user at 40, generation prompt at 90, in a 95-token prompt.
        #expect(PromptBoundaries.points(count: 95, messageStarts: [0, 40, 90]) == [40, 90])
        // A later turn: the agent boundary is still the first user message.
        #expect(PromptBoundaries.points(count: 300, messageStarts: [0, 40, 90, 150, 290]) == [40, 290])
        // BOS then system.
        #expect(PromptBoundaries.points(count: 95, messageStarts: [1, 40, 90]) == [40, 90])
        // No system message: only the conversation so far.
        #expect(PromptBoundaries.points(count: 95, messageStarts: [5, 90]) == [90])
        #expect(PromptBoundaries.points(count: 95, messageStarts: []) == [])
        #expect(PromptBoundaries.points(count: 95, messageStarts: [0]) == [])
        // Whitespace before a message start is left out (it renders differently next turn).
        let blank: Set<Int> = [39, 88, 89]
        #expect(
            PromptBoundaries.points(
                count: 95,
                messageStarts: [0, 40, 90],
                isSeparator: { blank.contains($0) }
            )
                == [39, 88]
        )
    }
}
