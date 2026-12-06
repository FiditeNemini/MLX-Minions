import Foundation
import MinionsEngine
import Testing

// turn-tokens (D-096): the bench measures how long each model turn runs, so per-model output
// limits are set from data (95th percentile), and turns that used the whole limit are counted.
@Suite struct TurnLengthsTests {
    @Test func percentilesAndTurnsAtTheLimit() {
        let tokens = Array(1...100)
        let lengths = TurnLengths(tokens, cap: 100)
        #expect(lengths.turns == 100)
        #expect(lengths.p50 == 50)
        #expect(lengths.p90 == 90)
        #expect(lengths.p95 == 95)
        #expect(lengths.max == 100)
        #expect(lengths.atCap == 2, "99 and 100")
        #expect(lengths.line == "100 turns: median 50, p90 90, p95 95, max 100 tokens; 2 used the whole 100")
    }

    @Test func emptyAndSmall() {
        #expect(TurnLengths([], cap: 8192).turns == 0)
        #expect(TurnLengths([], cap: 8192).line == "no turns")
        let one = TurnLengths([300], cap: 8192)
        #expect(one.p50 == 300 && one.p95 == 300 && one.atCap == 0)
        // Within a token of the limit counts as using it (stop tokens).
        #expect(TurnLengths([8191, 8192, 12], cap: 8192).atCap == 2)
    }
}
