import Testing

@testable import MinionsEngine

@Suite struct ReasoningSplitterTests {
    func split(_ chunks: [String], startsInReasoning: Bool = true) -> [GenerationEvent] {
        var splitter = ReasoningSplitter(startsInReasoning: startsInReasoning)
        var events = chunks.flatMap { splitter.feed($0) }
        events += splitter.finish()
        return events
    }

    @Test func thinkingThenAnswer() {
        #expect(
            split(["I should list.", "</think>", "\n\nHere it is."]) == [
                .reasoning("I should list."), .text("Here it is."),
            ]
        )
    }

    @Test func delimiterSplitAcrossChunks() {
        #expect(split(["plan</th", "ink>answer"]) == [.reasoning("plan"), .text("answer")])
    }

    @Test func explicitOpeningTagIsDropped() {
        #expect(split(["<think>\nplan</think>ok"]) == [.reasoning("plan"), .text("ok")])
    }

    @Test func notAThinkingModel() {
        #expect(split(["just text"], startsInReasoning: false) == [.text("just text")])
    }

    @Test func unterminatedReasoningStaysReasoning() {
        #expect(split(["still thinking"]) == [.reasoning("still thinking")])
    }
}
