import Foundation
import MinionsCore
import MinionsEngine
import Testing

// SE-001 (D-082): improvement memory. Each round of Improve becomes an attempt with what the
// Coach predicted and what happened; the next run's Coach reads a digest of it.

private let agentID = UUID()
private let c1 = AnswerKeyCase(input: "one", expected: "1")
private let c2 = AnswerKeyCase(input: "two", expected: "2")
private let c3 = AnswerKeyCase(input: "three", expected: "3")

private func run(_ instructions: String, _ passing: [AnswerKeyCase]) -> EvaluationRun {
    EvaluationRun(
        instructions: instructions,
        grades: [c1, c2, c3].map {
            CaseGrade(caseID: $0.id, answer: "a", pass: passing.contains($0), reason: "r")
        }
    )
}

@Suite struct ImprovementMemoryPlanTests {
    @Test func everyRoundBecomesAnAttemptAgainstTheVersionItBuiltOn() throws {
        let baseline = run("v0", [c1])
        let r1 = ImprovementRound(
            candidate: CoachCandidate(
                change: "Say the digit only",
                instructions: "v1",
                cause: "Answers spell numbers out",
                expectFixed: [c2.id, c3.id]
            ),
            run: run("v1", [c1, c2])
        )
        let r2 = ImprovementRound(
            candidate: CoachCandidate(change: "Be brief", instructions: "v2"),
            run: run("v2", [c2])
        )
        let result = ImprovementResult(baseline: baseline, rounds: [r1, r2], best: r1)
        let attempts = ImprovementMemory.attempts(
            from: result,
            scope: .agent(agentID),
            provenance: ImprovementProvenance(proposerModel: "m", workerModel: "m", evaluation: "answer key")
        )
        #expect(attempts.count == 2)
        #expect(attempts[0].rootCause == "Answers spell numbers out")
        #expect(attempts[0].prediction.expectFixed == [c2.id, c3.id])
        #expect(attempts[0].observed.basePassed == 1)
        #expect(attempts[0].observed.passed == 2)
        #expect(attempts[0].observed.fixed == [c2.id])
        #expect(attempts[0].observed.broken.isEmpty)
        #expect(attempts[0].decision == .pending, "the best waits for the user")
        #expect(attempts[0].provenance.round == 1)
        // Round 2 built on round 1 (the best so far): it fixed nothing and broke c1.
        #expect(attempts[1].rootCause == "Be brief", "no cause given: the change stands in")
        #expect(attempts[1].observed.basePassed == 2)
        #expect(attempts[1].observed.broken == [c1.id])
        #expect(attempts[1].decision == .discarded)
        #expect(attempts[1].provenance.round == 2)
    }

    @Test func digestSaysWhatWasTriedAndHowItWentNewestFirstAndBounded() {
        let old = ImprovementMemoryEntry(
            hypothesis: ImprovementHypothesis(
                scope: .agent(agentID),
                rootCause: "Answers spell numbers out",
                status: .confirmed,
                updatedAt: Date(timeIntervalSince1970: 10)
            ),
            attempts: [
                ImprovementAttemptRecord(
                    change: "Say the digit only",
                    prediction: ImprovementPrediction(expectFixed: [c2.id, c3.id]),
                    observed: ImprovementObservation(
                        basePassed: 1,
                        passed: 2,
                        total: 3,
                        fixed: [c2.id],
                        broken: [],
                        heldOutPassed: 9,
                        heldOutTotal: 10
                    ),
                    decision: .accepted,
                    createdAt: Date(timeIntervalSince1970: 10)
                )
            ]
        )
        let new = ImprovementMemoryEntry(
            hypothesis: ImprovementHypothesis(
                scope: .agent(agentID),
                rootCause: "Too wordy",
                status: .open,
                updatedAt: Date(timeIntervalSince1970: 20)
            ),
            attempts: [
                ImprovementAttemptRecord(
                    change: "Be brief",
                    prediction: ImprovementPrediction(),
                    observed: ImprovementObservation(
                        basePassed: 2,
                        passed: 1,
                        total: 3,
                        fixed: [],
                        broken: [c1.id]
                    ),
                    decision: .discarded,
                    createdAt: Date(timeIntervalSince1970: 20)
                )
            ]
        )
        let digest = ImprovementMemory.digest([old, new])
        #expect(digest.contains("Too wordy"))
        #expect(digest.contains("Be brief"))
        #expect(digest.contains("2 → 1 of 3"))
        #expect(digest.contains("did not help"))
        #expect(digest.contains("accepted by the user"))
        #expect(digest.range(of: "Too wordy")!.lowerBound < digest.range(of: "spell numbers")!.lowerBound)
        // Held-out results are the user's measure, never the proposer's.
        #expect(!digest.contains("9"), "held-out numbers stay out")
        #expect(!digest.lowercased().contains("held"))

        let many = (0..<200).map { n in
            ImprovementMemoryEntry(
                hypothesis: ImprovementHypothesis(
                    scope: .agent(agentID),
                    rootCause: "Cause \(n) " + String(repeating: "x", count: 200),
                    status: .open,
                    updatedAt: Date(timeIntervalSince1970: TimeInterval(n))
                ),
                attempts: []
            )
        }
        #expect(ImprovementMemory.digest(many).utf8.count <= ImprovementMemory.maxDigestBytes)
        #expect(ImprovementMemory.digest([]).isEmpty)
    }

    @Test func causesAreComparedLoosely() {
        #expect(
            ImprovementMemory.key("  Answers  spell\nnumbers OUT. ")
                == ImprovementMemory.key("answers spell numbers out")
        )
    }
}
