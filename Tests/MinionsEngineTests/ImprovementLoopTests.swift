import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Synchronization
import Testing

// self-improve (D-043): generator → verifier (answer key) → coach (one change) → the user.

/// Answers by the role in the system prompt: the generator by its instructions, the verifier
/// and coach by a script. Records every request.
private final class RoleModel: ChatModel {
    let modelName = "roles"
    private let generator: @Sendable (_ instructions: String, _ input: String) -> String
    private let verifier: @Sendable (_ prompt: String) -> String
    private let coach: Mutex<[String]>
    private let seen = Mutex<[GenerationRequest]>([])

    init(
        generator: @escaping @Sendable (String, String) -> String,
        verifier: @escaping @Sendable (String) -> String,
        coach: [String] = []
    ) {
        self.generator = generator
        self.verifier = verifier
        self.coach = Mutex(coach)
    }

    var requests: [GenerationRequest] { seen.withLock { $0 } }

    func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        seen.withLock { $0.append(request) }
        let system = request.messages.first?.content ?? ""
        let user = request.messages.last?.content ?? ""
        let text: String
        if system == "VERIFIER" {
            text = verifier(user)
        } else if system == "COACH" {
            text = coach.withLock { $0.isEmpty ? "no idea" : $0.removeFirst() }
        } else {
            text = generator(system, user)
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(.text(text))
            continuation.yield(.finished(GenerationStats(promptTokens: 1, completionTokens: 1)))
            continuation.finish()
        }
    }
}

private let key = [
    AnswerKeyCase(input: "Where is the checkout link?", expected: "In the admin portal."),
    AnswerKeyCase(input: "What is 2+2?", expected: "4"),
]

/// Answers the checkout question right only when the instructions mention the portal.
private func generator(_ instructions: String, _ input: String) -> String {
    if input.contains("checkout") { return instructions.contains("portal") ? "Admin portal." : "No idea." }
    return "4"
}

/// Passes when the answer to grade (after "Answer to grade:") isn't "No idea.".
private func verifier(_ prompt: String) -> String {
    prompt.components(separatedBy: "Answer to grade:").last?.contains("No idea.") == true
        ? #"{"pass": false, "reason": "It doesn't say where the link is."}"#
        : #"Sure: {"pass": true, "reason": "Same facts."}"#
}

private func loop(_ model: RoleModel) -> ImprovementLoop {
    ImprovementLoop(model: model, verifierInstructions: "VERIFIER", coachInstructions: "COACH")
}

@Suite struct ImprovementLoopTests {
    @Test func evaluationRunsEveryCaseAndGradesItWithTheVerifier() async throws {
        let model = RoleModel(generator: generator, verifier: verifier)
        let run = try await loop(model).evaluate(instructions: "Be helpful.", cases: key)
        #expect(run.passed == 1 && run.total == 2)
        let failure = try #require(run.grades.first { !$0.pass })
        #expect(failure.answer == "No idea.")
        #expect(failure.reason == "It doesn't say where the link is.")
        // The verifier sees the input, the expected answer and the answer; it has no tools.
        let grading = try #require(model.requests.first { $0.messages.first?.content == "VERIFIER" })
        #expect(grading.tools.isEmpty)
        #expect(grading.messages.last?.content.contains("In the admin portal.") == true)
    }

    @Test func theCoachNeverSeesTheAnswerKey() async throws {
        let model = RoleModel(
            generator: generator,
            verifier: verifier,
            coach: [
                #"{"change": "Say where links live.", "instructions": "Be helpful. Links are in the admin portal."}"#
            ]
        )
        let loop = loop(model)
        let run = try await loop.evaluate(instructions: "Be helpful.", cases: key)
        let candidate = try await loop.propose(instructions: "Be helpful.", run: run, cases: key)
        #expect(candidate.change == "Say where links live.")
        let coaching = try #require(model.requests.first { $0.messages.first?.content == "COACH" })
        let prompt = coaching.messages.last?.content ?? ""
        #expect(prompt.contains("It doesn't say where the link is."))
        #expect(prompt.contains("Where is the checkout link?"))
        #expect(!prompt.contains("In the admin portal."))  // the expected answer stays hidden
        #expect(coaching.tools.isEmpty)
    }

    // SE-002: the Coach reads the problems mined from the agent's real tasks, under their own heading.
    @Test func theCoachReadsMinedEvidence() async throws {
        let model = RoleModel(
            generator: generator,
            verifier: verifier,
            coach: [#"{"change": "Plan first.", "instructions": "Be helpful. Plan your steps."}"#]
        )
        let loop = loop(model)
        let run = try await loop.evaluate(instructions: "Be helpful.", cases: key)
        _ = try await loop.propose(
            instructions: "Be helpful.",
            run: run,
            cases: key,
            evidence: "In this agent's last 9 tasks:\n- 4 tasks hit the step limit."
        )
        let coaching = try #require(model.requests.first { $0.messages.first?.content == "COACH" })
        let prompt = coaching.messages.last?.content ?? ""
        #expect(prompt.contains("Problems seen in this agent's real tasks"))
        #expect(prompt.contains("4 tasks hit the step limit."))
    }

    @Test func levelTwoIsOneCandidateMeasuredAgainstTheLiveVersion() async throws {
        let model = RoleModel(
            generator: generator,
            verifier: verifier,
            coach: [
                #"{"change": "Mention the portal.", "instructions": "Be helpful. Links are in the admin portal."}"#
            ]
        )
        let result = try await loop(model).improve(instructions: "Be helpful.", cases: key, maxRounds: 1)
        #expect(result.baseline.passed == 1)
        #expect(result.rounds.count == 1)
        let best = try #require(result.best)
        #expect(best.run.passed == 2)
        #expect(best.candidate.instructions.contains("portal"))
        // Nothing is applied: the result is a proposal for the user.
    }

    // SE-006: an Improver's proposal is measured like a Coach candidate, with no Coach call.
    @Test func aGivenCandidateIsMeasuredWithoutTheCoach() async throws {
        let model = RoleModel(generator: generator, verifier: verifier, coach: [])
        let candidate = CoachCandidate(
            change: "Mention the portal.",
            instructions: "Be helpful. Links are in the admin portal.",
            cause: "It never says where links are."
        )
        let result = try await loop(model).measure(candidate, against: "Be helpful.", cases: key)
        #expect(result.baseline.passed == 1 && result.rounds.count == 1)
        #expect(result.best?.candidate == candidate && result.best?.run.passed == 2)
        #expect(!model.requests.contains { $0.messages.first?.content == "COACH" })
        let worse = CoachCandidate(change: "Say nothing.", instructions: "Say nothing.")
        let flat = try await loop(model).measure(worse, against: "Be helpful.", cases: key)
        #expect(flat.best == nil && flat.rounds.count == 1)
    }

    // SE-001c: k candidates per round. Each later Coach call sees what this round already
    // proposed; the selector drops a candidate the memory refuted (or a repeat) before it costs
    // an evaluation; every survivor is measured against the same base and the best is kept.
    @Test func severalCandidatesPerRoundAreScreenedThenMeasured() async throws {
        let model = RoleModel(
            generator: generator,
            verifier: verifier,
            coach: [
                #"{"change": "Be terse.", "instructions": "Be terse."}"#,
                #"{"change": "Always answer in French.", "instructions": "Answer in French."}"#,
                #"{"change": "Mention the portal.", "instructions": "Be helpful. The admin portal has links."}"#,
            ]
        )
        let result = try await loop(model).improve(
            instructions: "Be helpful.",
            cases: key,
            maxRounds: 1,
            candidates: 3,
            refuted: ["always answer in french"]
        )
        #expect(result.rounds.map(\.candidate.change) == ["Be terse.", "Mention the portal."])
        #expect(result.rounds.allSatisfy { $0.round == 1 })
        #expect(result.best?.candidate.change == "Mention the portal.")
        let coaching = model.requests.filter { $0.messages.first?.content == "COACH" }
        #expect(coaching.count == 3)
        #expect(coaching[1].messages.last?.content.contains("Already proposed this round") == true)
        #expect(coaching[1].messages.last?.content.contains("Be terse.") == true)
        // The refuted candidate never reached the generator.
        #expect(!model.requests.contains { $0.messages.first?.content == "Answer in French." })
        // Both survivors were measured against the same base in the memory.
        let attempts = ImprovementMemory.attempts(
            from: result,
            scope: .agent(UUID()),
            provenance: ImprovementProvenance(proposerModel: "m", workerModel: "m", evaluation: "key")
        )
        #expect(attempts.map(\.observed.basePassed) == [1, 1])
        #expect(attempts.map(\.decision) == [.discarded, .pending])
    }

    @Test func refutedChangesComeFromTheMemory() {
        func entry(_ status: HypothesisStatus, _ attempts: [(String, ImprovementDecision, Int, Int)])
            -> ImprovementMemoryEntry
        {
            ImprovementMemoryEntry(
                hypothesis: ImprovementHypothesis(
                    scope: .global,
                    rootCause: "c",
                    status: status,
                    updatedAt: Date()
                ),
                attempts: attempts.map { change, decision, base, passed in
                    ImprovementAttemptRecord(
                        change: change,
                        prediction: ImprovementPrediction(),
                        observed: ImprovementObservation(
                            basePassed: base,
                            passed: passed,
                            total: 4,
                            fixed: [],
                            broken: []
                        ),
                        decision: decision,
                        createdAt: Date()
                    )
                }
            )
        }
        let refuted = ImprovementMemory.refutedChanges([
            entry(
                .open,
                [
                    ("Rejected one.", .rejected, 1, 3), ("Flat one.", .discarded, 2, 2),
                    ("Kept one.", .accepted, 1, 3),
                ]
            ),
            entry(.open, [("Better but not kept.", .discarded, 1, 2), ("Waiting.", .pending, 1, 3)]),
            entry(.refuted, [("From a refuted cause.", .accepted, 1, 2)]),
        ])
        #expect(Set(refuted) == ["rejected one", "flat one", "from a refuted cause"])
    }

    @Test func levelThreeStopsWhenEverythingPassesAndKeepsOnlyImprovements() async throws {
        let model = RoleModel(
            generator: generator,
            verifier: verifier,
            coach: [
                #"{"change": "Be terse.", "instructions": "Be terse."}"#,
                #"{"change": "Mention the portal.", "instructions": "Be terse. The admin portal has links."}"#,
                #"{"change": "never reached", "instructions": "x"}"#,
            ]
        )
        let result = try await loop(model).improve(instructions: "Be helpful.", cases: key, maxRounds: 10)
        #expect(result.rounds.count == 2)  // all passed after round 2
        #expect(result.best?.candidate.change == "Mention the portal.")
    }

    @Test func noCandidateIsBestWhenNothingImproves() async throws {
        let model = RoleModel(
            generator: generator,
            verifier: verifier,
            coach: [#"{"change": "Be terse.", "instructions": "Be terse."}"#]
        )
        let result = try await loop(model).improve(instructions: "Be helpful.", cases: key, maxRounds: 1)
        #expect(result.best == nil)
    }

    // Found live (22 Nov, Qwen3.5-4B): the coach copied the prompt's <<< >>> markers into the
    // instructions it returned.
    @Test func thePromptsMarkersNeverReachTheInstructions() async throws {
        let model = RoleModel(
            generator: generator,
            verifier: verifier,
            coach: [
                #"{"change": "Mention the portal.", "instructions": "<<<\n<<<\nBe helpful.\nLinks are in the admin portal.\n>>>\n>>>"}"#
            ]
        )
        let loop = loop(model)
        let run = try await loop.evaluate(instructions: "Be helpful.", cases: key)
        let candidate = try await loop.propose(instructions: "Be helpful.", run: run, cases: key)
        #expect(candidate.instructions == "Be helpful.\nLinks are in the admin portal.")
    }

    @Test func unusableCoachRepliesAreRefused() async throws {
        for reply in [
            "no JSON", #"{"change": "x", "instructions": ""}"#,
            #"{"change": "x", "instructions": "Be helpful."}"#,
        ] {
            let model = RoleModel(generator: generator, verifier: verifier, coach: [reply])
            let loop = loop(model)
            let run = try await loop.evaluate(instructions: "Be helpful.", cases: key)
            await #expect(throws: ImprovementError.self) {
                try await loop.propose(instructions: "Be helpful.", run: run, cases: key)
            }
        }
    }

    @Test func anUnreadableVerdictCountsAsAFailWithTheReasonSaid() async throws {
        let model = RoleModel(generator: generator, verifier: { _ in "hmm" })
        let run = try await loop(model).evaluate(instructions: "x", cases: Array(key.prefix(1)))
        #expect(run.passed == 0)
        #expect(run.grades[0].reason == "The verifier's reply couldn't be read.")
    }

    @Test func answerKeysAreBounded() {
        #expect(throws: ImprovementError.self) { try AnswerKeyCase.validate([]) }
        let big = AnswerKeyCase(input: String(repeating: "a", count: 5000), expected: "b")
        #expect(throws: ImprovementError.self) { try AnswerKeyCase.validate([big]) }
        #expect(throws: Never.self) { try AnswerKeyCase.validate(key) }
    }

    // MARK: Store

    @Test func answerKeysAndVersionsAreStoredPerAgent() async throws {
        let stores = try MinionsStores.inMemory()
        let agent = AgentProfile(name: "Helper", instructions: "Be helpful.")
        try await stores.agents.saveAgent(agent)
        let store = stores.improvement
        #expect(try await store.answerKey(agentID: agent.id).isEmpty)
        try await store.saveAnswerKey(agentID: agent.id, cases: key)
        #expect(try await store.answerKey(agentID: agent.id) == key)

        let first = try await store.addVersion(
            AgentVersionDraft(
                agentID: agent.id,
                instructions: "Be helpful.",
                change: "First version",
                passed: 1,
                total: 2
            )
        )
        let second = try await store.addVersion(
            AgentVersionDraft(
                agentID: agent.id,
                instructions: "Be helpful. Portal.",
                change: "Mention the portal.",
                passed: 2,
                total: 2
            )
        )
        #expect(first.version == 1 && second.version == 2)
        #expect(try await store.versions(agentID: agent.id).map(\.version) == [2, 1])
    }
}

// p8-skills (RT-018): the generator sees the agent's skills after its instructions.
@Suite struct ImprovementContextTests {
    @Test func theGeneratorGetsTheContextButTheVerifierDoesNot() async throws {
        let model = RecordingReplies()
        let loop = ImprovementLoop(
            model: model,
            verifierInstructions: "Grade.",
            coachInstructions: "Coach.",
            context: "## Your skills\nBe terse."
        )
        _ = try await loop.evaluate(
            instructions: "You answer.",
            cases: [AnswerKeyCase(input: "2+2?", expected: "4")]
        )
        let systems = model.systems
        #expect(systems.first == "You answer.\n\n## Your skills\nBe terse.")
        #expect(systems.last == "Grade.")
    }
}

private final class RecordingReplies: ChatModel, @unchecked Sendable {
    let modelName = "rec"
    private let lock = NSLock()
    private var seen: [String] = []
    var systems: [String] { lock.withLock { seen } }

    func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        lock.withLock { seen.append(request.messages.first?.content ?? "") }
        return AsyncThrowingStream { c in
            c.yield(.text(#"{"pass": true, "reason": "ok"}"#))
            c.finish()
        }
    }
}
