import Foundation
import MinionsCore
import MinionsEngine
import Testing

@testable import MinionsPresentation

// SE-001c (Improve ▸ Memory): what the improvers remembered, for the user to read. The user is
// the measure, so held-out results are shown here (they never reach a proposer).
@Suite struct ImprovementMemoryOverviewTests {
    private let agent = UUID()

    private func attempt(
        _ change: String,
        base: Int,
        passed: Int,
        of total: Int,
        _ decision: ImprovementDecision,
        heldOut: (Int, Int)? = nil,
        at seconds: Double
    ) -> ImprovementAttemptRecord {
        ImprovementAttemptRecord(
            change: change,
            prediction: ImprovementPrediction(expectFixed: [UUID(), UUID()]),
            observed: ImprovementObservation(
                basePassed: base,
                passed: passed,
                total: total,
                fixed: [UUID()],
                broken: [],
                heldOutPassed: heldOut?.0,
                heldOutTotal: heldOut?.1
            ),
            decision: decision,
            createdAt: Date(timeIntervalSince1970: seconds)
        )
    }

    @Test func causesAndAttemptsReadAsSentences() {
        let entries = [
            ImprovementMemoryEntry(
                hypothesis: ImprovementHypothesis(
                    scope: .agent(agent),
                    rootCause: "Answers spell numbers out",
                    status: .confirmed,
                    updatedAt: Date(timeIntervalSince1970: 20)
                ),
                attempts: [
                    attempt("Say digits", base: 1, passed: 3, of: 3, .accepted, heldOut: (2, 2), at: 20),
                    attempt("Digits only", base: 1, passed: 1, of: 3, .discarded, at: 10),
                ]
            )
        ]
        let overview = ImprovementMemoryOverview(entries: entries, evidence: [])
        let cause = try! #require(overview.causes.first)
        #expect(cause.title == "Answers spell numbers out")
        #expect(cause.status == "Confirmed")
        #expect(cause.attempts.map(\.change) == ["Say digits", "Digits only"])
        let best = cause.attempts[0]
        #expect(best.result == "1 → 3 of 3 passed; expected to fix 2, fixed 1; held-out 2 of 2")
        #expect(best.decision == "Accepted")
        #expect(cause.attempts[1].decision == "Did not help")
        #expect(overview.isEmpty == false)
    }

    @Test func problemsAreCountedByKindMostCommonFirst() {
        let tasks = (0..<3).map { _ in UUID() }
        let evidence =
            tasks.map {
                ImprovementEvidence(
                    scope: .agent(agent),
                    kind: .stepLimit,
                    taskID: $0,
                    count: 1,
                    observedAt: Date()
                )
            } + [
                ImprovementEvidence(
                    scope: .agent(agent),
                    kind: .malformedToolCall,
                    taskID: tasks[1],
                    count: 5,
                    observedAt: Date()
                )
            ]
        let overview = ImprovementMemoryOverview(entries: [], evidence: evidence)
        #expect(
            overview.problems.map(\.label) == [
                "Hit the step limit", "Sent malformed tool calls that had to be retried",
            ]
        )
        #expect(overview.problems.map(\.tasks) == [3, 1])
        #expect(overview.problems[1].detail == "1 task, 5 times")
        #expect(overview.problems[0].detail == "3 tasks")
        #expect(ImprovementMemoryOverview(entries: [], evidence: []).isEmpty)
    }
}
