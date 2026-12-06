import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Synchronization
import Testing

// p8-tuner (RT-005, D-048): one allowlisted change, measured by the benchmark, approved by the user.

private func summary(runs: Int, passes: Int, holdOutRuns: Int = 0, holdOutPasses: Int = 0) -> ConfigSummary {
    var s = ConfigSummary()
    s.runs = runs
    s.passes = passes
    s.holdOutRuns = holdOutRuns
    s.holdOutPasses = holdOutPasses
    s.medianWallMS = 1500
    return s
}

private func evidence(
    quality: String,
    overall: String,
    aHold: Int = 1,
    bHold: Int = 1
) -> TuningEvidence {
    TuningEvidence(
        current: summary(runs: 10, passes: 6, holdOutRuns: 2, holdOutPasses: aHold),
        candidate: summary(runs: 10, passes: 8, holdOutRuns: 2, holdOutPasses: bHold),
        verdict: Verdict(quality: quality, speed: "noise", overall: overall),
        repeats: 2
    )
}

private func proposal(_ status: TuningStatus, base: GenerationSettings = GenerationSettings())
    -> TuningProposal
{
    TuningProposal(
        model: "scripted",
        taskType: .general,
        base: base,
        change: TunerChange(knob: .temperature, value: .number(0.2)),
        rationale: "Steadier answers.",
        evidence: evidence(quality: "better", overall: "better"),
        status: status
    )
}

@Suite struct TunerChangeTests {
    @Test func changesStayInTheAllowlistAndBounds() throws {
        let base = GenerationSettings(temperature: 0.6)
        #expect(try TunerChange(knob: .temperature, value: .number(0.3)).apply(to: base).temperature == 0.3)
        #expect(try TunerChange(knob: .topK, value: .number(40)).apply(to: base).topK == 40)
        #expect(
            try TunerChange(knob: .prompt, value: .text(" Check your work. ")).apply(to: base).prompt
                == "Check your work."
        )
        let refused: [TunerChange] = [
            TunerChange(knob: .temperature, value: .number(1.6)),
            TunerChange(knob: .temperature, value: .number(0.6)),  // no change
            TunerChange(knob: .topK, value: .number(40.5)),
            TunerChange(knob: .maxTokens, value: .number(100)),
            TunerChange(knob: .topP, value: .text("0.9")),
            TunerChange(knob: .prompt, value: .number(1)),
            TunerChange(
                knob: .prompt,
                value: .text(String(repeating: "x", count: TunerKnob.maxPromptBytes + 1))
            ),
            TunerChange(knob: .minP, value: .number(.nan)),
        ]
        for change in refused {
            #expect(throws: TunerError.self, "\(change)") { try change.apply(to: base) }
        }
    }

    @Test func describesTheChange() {
        let base = GenerationSettings(temperature: 0.6)
        #expect(
            TunerChange(knob: .temperature, value: .number(0.3)).describe(from: base)
                == "temperature 0.6 → 0.3"
        )
        #expect(
            TunerChange(knob: .maxTokens, value: .number(4096)).describe(from: base)
                == "max_tokens default → 4096"
        )
    }

    @Test func repliesAreParsedStrictly() throws {
        let (change, why) = try TunerPrompt.parse(
            #"<think>hmm {"x":1}</think>{"field": "top_p", "value": 0.9, "rationale": "Narrower."}"#
        )
        #expect(change == TunerChange(knob: .topP, value: .number(0.9)))
        #expect(why == "Narrower.")
        #expect(
            try TunerPrompt.parse(#"{"field": "prompt", "value": "Be exact.", "rationale": "r"}"#).0.value
                == .text("Be exact.")
        )
        for bad in [
            "nothing", #"{"field": "grants", "value": 1, "rationale": "r"}"#,
            #"{"field": "top_p", "value": true, "rationale": "r"}"#,
            #"{"field": "top_p", "value": "about 0.9", "rationale": "r"}"#,
            #"{"field": "prompt", "value": 3, "rationale": "r"}"#,
            #"{"field": "top_p", "value": 0.9}"#,
        ] {
            #expect(throws: TunerError.self, "\(bad)") { try TunerPrompt.parse(bad) }
        }
    }

    // UAT 24 Nov: a 9B tuner's replies failed twice on "field". Harmless spellings are mapped to
    // the knob; anything else is refused with what was sent, so the user can tell model from prompt.
    @Test func harmlessSpellingsOfAFieldAreAccepted() throws {
        let cases: [(String, TunerKnob)] = [
            ("Temperature", .temperature), ("temp", .temperature), ("top-p", .topP), ("topP", .topP),
            ("Top P", .topP), ("top_k", .topK), ("minP", .minP), ("repetitionPenalty", .repetitionPenalty),
            ("repeat_penalty", .repetitionPenalty), ("maxTokens", .maxTokens), ("max_new_tokens", .maxTokens),
            ("system_prompt", .prompt), ("prompt_addition", .prompt),
        ]
        for (spelling, knob) in cases {
            let value = knob == .prompt ? #""Be exact.""# : "1"
            let text = #"{"field": ""# + spelling + #"", "value": "# + value + #", "rationale": "r"}"#
            #expect(try TunerPrompt.parse(text).0.knob == knob, "\(spelling)")
        }
    }

    @Test func aQuotedNumberIsANumber() throws {
        let change = try TunerPrompt.parse(#"{"field": "top_p", "value": "0.9", "rationale": "r"}"#).0
        #expect(change == TunerChange(knob: .topP, value: .number(0.9)))
    }

    @Test func theShorthandWithTheFieldAsKeyIsAccepted() throws {
        let change = try TunerPrompt.parse(#"{"temperature": 0.4, "rationale": "Steadier."}"#).0
        #expect(change == TunerChange(knob: .temperature, value: .number(0.4)))
    }

    @Test func aRefusalSaysWhatWasSent() {
        do {
            _ = try TunerPrompt.parse(#"{"field": "beam_width", "value": 4, "rationale": "r"}"#)
            Issue.record("expected a refusal")
        } catch {
            #expect(error.localizedDescription.contains("got \"beam_width\""))
        }
        do {
            _ = try TunerPrompt.parse("I suggest lowering the temperature.")
            Issue.record("expected a refusal")
        } catch {
            #expect(error.localizedDescription.contains("I suggest lowering"))
        }
    }

    @Test func theBriefNeverShowsHoldOutNumbers() {
        let earlier = proposal(.notBetter)
        let messages = TunerPrompt.messages(
            model: "scripted",
            type: .general,
            current: GenerationSettings(),
            history: [earlier]
        )
        let brief = messages[1].content
        // 6 passes of 10 with 1 of 2 hold-out → 5/8 visible; 8 of 10 with 1 hold-out → 7/8.
        #expect(brief.contains("current 5/8"))
        #expect(brief.contains("candidate 7/8"))
        #expect(!brief.contains("6/10") && !brief.lowercased().contains("hold-out passes"))
        #expect(brief.contains("- temperature: unset"))
    }

    @Test func theGateNeedsAWinAndNoLostHoldOuts() {
        #expect(TuningGate.accept(evidence(quality: "better", overall: "better")))
        #expect(TuningGate.accept(evidence(quality: "noise", overall: "faster")))
        #expect(!TuningGate.accept(evidence(quality: "noise", overall: "noise")))
        #expect(!TuningGate.accept(evidence(quality: "worse", overall: "worse")))
        #expect(!TuningGate.accept(evidence(quality: "better", overall: "better", aHold: 2, bHold: 1)))
    }
}

@Suite struct TuningStoreTests {
    @Test func proposalsAreDecidedOnceAndOnlyWhenPending() async throws {
        let stores = try MinionsStores.inMemory()
        let pending = proposal(.pending)
        let lost = proposal(.notBetter)
        try await stores.tuning.insert(pending)
        try await stores.tuning.insert(lost)
        #expect(try await stores.tuning.proposals().count == 2)
        let rejected = try await TuningDecision.reject(pending.id, proposals: stores.tuning)
        #expect(rejected.status == .rejected && rejected.decidedAt != nil)
        await #expect(throws: TunerError.notPending) {
            try await TuningDecision.reject(pending.id, proposals: stores.tuning)
        }
        await #expect(throws: TunerError.notPending) {
            try await TuningDecision.reject(lost.id, proposals: stores.tuning)
        }
        await #expect(throws: TunerError.self) {
            try await stores.tuning.decide(id: lost.id, status: .pending)
        }
    }

    @Test func approvingSavesTheNextProfileVersionUnlessTheProfileMoved() async throws {
        let stores = try MinionsStores.inMemory()
        let first = proposal(.pending)
        try await stores.tuning.insert(first)
        let approved = try await TuningDecision.approve(
            first.id,
            proposals: stores.tuning,
            profiles: stores.modelProfiles
        )
        #expect(approved.status == .approved)
        let profile = try #require(try await stores.modelProfiles.current(for: "scripted", type: .general))
        #expect(profile.settings.temperature == 0.2)
        #expect(profile.note == "Tuner: temperature default → 0.2")

        // Made against the old (empty) settings: the profile has moved since.
        let stale = proposal(.pending)
        try await stores.tuning.insert(stale)
        let decided = try await TuningDecision.approve(
            stale.id,
            proposals: stores.tuning,
            profiles: stores.modelProfiles
        )
        #expect(decided.status == .outOfDate)
        #expect(try await stores.modelProfiles.profiles().count == 1)
    }
}

/// Replies with the next scripted text to each request (the last one repeats), and keeps the requests.
private final class RepliesModel: ChatModel {
    let modelName = "scripted"
    private let replies: Mutex<[String]>
    private let seen = Mutex<[GenerationRequest]>([])

    init(_ replies: [String]) { self.replies = Mutex(replies) }

    var requests: [GenerationRequest] { seen.withLock { $0 } }

    func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        seen.withLock { $0.append(request) }
        let text = replies.withLock { $0.count > 1 ? $0.removeFirst() : ($0.first ?? "") }
        return AsyncThrowingStream { continuation in
            continuation.yield(.text(text))
            continuation.yield(.finished(GenerationStats(promptTokens: 5, completionTokens: 3)))
            continuation.finish()
        }
    }
}

@Suite struct TuningRunTests {
    @Test func aRunRetriesABadReplyMeasuresAndRecords() async throws {
        let stores = try MinionsStores.inMemory()
        let tuner = RepliesModel([
            "no idea",
            #"{"field": "temperature", "value": 0.2, "rationale": "Less variance."}"#,
        ])
        let target = RepliesModel(["OK"])
        let run = TuningRun(
            tuner: tuner,
            target: target,
            modelID: "scripted",
            profiles: stores.modelProfiles,
            proposals: stores.tuning,
            benchStores: nil,
            repeats: 1
        )
        let made = try await run.propose(type: .writing)
        #expect(made.change == TunerChange(knob: .temperature, value: .number(0.2)))
        #expect(made.status == .notBetter)  // both sides answer the same: no win
        #expect(tuner.requests.count == 2)
        #expect(tuner.requests[1].messages[1].content.contains("could not be used"))
        // Each side ran with its own settings.
        let temperatures = Set(target.requests.map(\.temperature))
        #expect(temperatures.contains(0.2) && temperatures.contains(0.6))
        #expect(try await stores.tuning.proposals().map(\.id) == [made.id])
    }

    @Test func aRepeatedChangeIsRefused() async throws {
        let stores = try MinionsStores.inMemory()
        try await stores.tuning.insert(proposal(.notBetter))
        let tuner = RepliesModel([#"{"field": "temperature", "value": 0.2, "rationale": "Again."}"#])
        let run = TuningRun(
            tuner: tuner,
            target: RepliesModel(["OK"]),
            modelID: "scripted",
            profiles: stores.modelProfiles,
            proposals: stores.tuning,
            benchStores: nil
        )
        await #expect(throws: TunerError.self) { try await run.propose(type: .general) }
        #expect(tuner.requests.count == 2)
    }

    @Test func benchSettingsReachTheModelAndThePrompt() async throws {
        let target = RepliesModel(["OK"])
        let runner = BenchRunner(
            configs: [
                BenchConfig(
                    label: "x",
                    model: target,
                    settings: GenerationSettings(
                        temperature: 0.1,
                        topK: 20,
                        maxTokens: 700,
                        prompt: "Be exact."
                    )
                )
            ],
            suite: "writing",
            repeats: 1
        )
        _ = try await runner.run()
        let request = try #require(target.requests.last)
        #expect(request.temperature == 0.1 && request.sampling.topK == 20 && request.maxTokens == 700)
        #expect(request.messages[0].content.hasSuffix("\n\nBe exact."))
        #expect(target.requests.first?.maxTokens == 64)  // the warm-up keeps its own limit
    }
}

// p8-tuner: the rollback watch on real task outcomes.
@Suite struct TuningRollbackTests {
    private func task(_ state: TaskState, settings: GenerationSettings?) -> TaskRecord {
        var t = TaskRecord(
            id: UUID(),
            agentID: UUID(),
            request: "r",
            grants: [],
            createdAt: Date(),
            updatedAt: Date()
        )
        t.state = state
        t.modelID = "scripted"
        t.taskType = .general
        t.modelProfile = settings.map {
            ModelProfile(model: "scripted", taskType: .general, version: 1, settings: $0)
        }
        return t
    }

    private func approvedSetup() async throws -> (EngineStores, TuningProposal) {
        let stores = try MinionsStores.inMemory()
        let p = proposal(.pending)
        try await stores.tuning.insert(p)
        let approved = try await TuningDecision.approve(
            p.id,
            proposals: stores.tuning,
            profiles: stores.modelProfiles
        )
        return (stores, approved)
    }

    @Test func aClearlyWorseChangeGetsOneRollbackProposal() async throws {
        let (stores, approved) = try await approvedSetup()
        let tuned = GenerationSettings(temperature: 0.2)
        let tasks =
            (0..<12).map { _ in task(.completed, settings: nil) }
            + (0..<12).map { i in task(i < 2 ? .completed : .failed, settings: tuned) }
            + [task(.cancelled, settings: tuned)]
        let made = try await TuningRollback.watch(
            tasks: tasks,
            proposals: stores.tuning,
            profiles: stores.modelProfiles
        )
        #expect(made.count == 1)
        let rollback = try #require(made.first)
        #expect(rollback.rollbackOf == approved.id && rollback.restore == GenerationSettings())
        #expect(rollback.summary == "Undo temperature default → 0.2")
        #expect(rollback.evidence.candidate.runs == 12)  // the cancelled one is set aside
        // Only once.
        #expect(
            try await TuningRollback.watch(
                tasks: tasks,
                proposals: stores.tuning,
                profiles: stores.modelProfiles
            ).isEmpty
        )
        // Approving restores the earlier settings as a new version.
        _ = try await TuningDecision.approve(
            rollback.id,
            proposals: stores.tuning,
            profiles: stores.modelProfiles
        )
        let now = try await stores.modelProfiles.current(for: "scripted", type: .general)
        #expect(now?.settings == GenerationSettings() && now?.version == 2)
        #expect(now?.note.hasPrefix("Tuner: Undo") == true)
    }

    @Test func tooFewTasksOrNoisyDifferencesProposeNothing() async throws {
        let (stores, _) = try await approvedSetup()
        let tuned = GenerationSettings(temperature: 0.2)
        let few =
            (0..<12).map { _ in task(.completed, settings: nil) }
            + (0..<5).map { _ in task(.failed, settings: tuned) }
        #expect(
            try await TuningRollback.watch(
                tasks: few,
                proposals: stores.tuning,
                profiles: stores.modelProfiles
            ).isEmpty
        )
        let noisy =
            (0..<12).map { i in task(i < 9 ? .completed : .failed, settings: nil) }
            + (0..<12).map { i in task(i < 8 ? .completed : .failed, settings: tuned) }
        #expect(
            try await TuningRollback.watch(
                tasks: noisy,
                proposals: stores.tuning,
                profiles: stores.modelProfiles
            ).isEmpty
        )
    }
}

// SE-001b (D-082): the Tuner reads its model's improvement memory before proposing and records
// each measured proposal there (scope: model + task type); held-out results are stored but never
// reach the tuner; the user's decision on the proposal is the attempt's decision.
@Suite struct TunerMemoryTests {
    private let scope = ImprovementScope.model(id: "scripted", taskType: "writing")

    @Test func aMeasuredProposalIsRecordedWithItsCause() async throws {
        let stores = try MinionsStores.inMemory()
        let tuner = RepliesModel([
            #"{"field": "temperature", "value": 0.2, "cause": "Answers drift off format at 0.6.", "rationale": "Less variance."}"#
        ])
        let run = TuningRun(
            tuner: tuner,
            target: RepliesModel(["OK"]),
            modelID: "scripted",
            profiles: stores.modelProfiles,
            proposals: stores.tuning,
            benchStores: nil,
            repeats: 1,
            memory: stores.memory
        )
        let made = try await run.propose(type: .writing)
        let entries = try await stores.memory.memory(scope: scope, limit: 10)
        let entry = try #require(entries.first)
        #expect(entries.count == 1)
        #expect(entry.hypothesis.rootCause == "Answers drift off format at 0.6.")
        let attempt = try #require(entry.attempts.first)
        #expect(attempt.id == made.id)
        #expect(attempt.target == .modelSettings)
        #expect(attempt.change == made.summary)
        #expect(attempt.decision == .discarded)  // not better: never offered
        let visible = made.evidence.candidate.runs - made.evidence.candidate.holdOutRuns
        #expect(attempt.observed.total == visible)
        #expect(
            attempt.provenance.workerModel == "scripted" && attempt.provenance.evaluation == "bench: writing"
        )
    }

    @Test func withoutACauseTheChangeIsTheCause() async throws {
        let stores = try MinionsStores.inMemory()
        let run = TuningRun(
            tuner: RepliesModel([#"{"field": "top_k", "value": 40, "rationale": "Narrower."}"#]),
            target: RepliesModel(["OK"]),
            modelID: "scripted",
            profiles: stores.modelProfiles,
            proposals: stores.tuning,
            benchStores: nil,
            repeats: 1,
            memory: stores.memory
        )
        let made = try await run.propose(type: .writing)
        let entry = try #require(try await stores.memory.memory(scope: scope, limit: 10).first)
        #expect(entry.hypothesis.rootCause == made.summary)
    }

    @Test func theBriefCarriesTheMemoryButNeverHeldOutResults() async throws {
        let stores = try MinionsStores.inMemory()
        _ = try await stores.memory.record([
            NewImprovementAttempt(
                scope: scope,
                rootCause: "Replies run too long",
                target: .modelSettings,
                change: "max_tokens default → 900",
                prediction: ImprovementPrediction(),
                observed: ImprovementObservation(
                    basePassed: 5,
                    passed: 3,
                    total: 8,
                    fixed: [],
                    broken: [],
                    heldOutPassed: 77,
                    heldOutTotal: 99
                ),
                decision: .discarded,
                provenance: ImprovementProvenance(
                    proposerModel: "t",
                    workerModel: "scripted",
                    evaluation: "bench"
                )
            )
        ])
        // Another model's memory stays out.
        _ = try await stores.memory.record([
            NewImprovementAttempt(
                scope: .model(id: "other", taskType: "writing"),
                rootCause: "Someone else's cause",
                target: .modelSettings,
                change: "x",
                prediction: ImprovementPrediction(),
                observed: ImprovementObservation(basePassed: 1, passed: 1, total: 1, fixed: [], broken: []),
                decision: .discarded,
                provenance: ImprovementProvenance(
                    proposerModel: "t",
                    workerModel: "other",
                    evaluation: "bench"
                )
            )
        ])
        let tuner = RepliesModel([#"{"field": "temperature", "value": 0.2, "rationale": "r"}"#])
        let run = TuningRun(
            tuner: tuner,
            target: RepliesModel(["OK"]),
            modelID: "scripted",
            profiles: stores.modelProfiles,
            proposals: stores.tuning,
            benchStores: nil,
            repeats: 1,
            memory: stores.memory
        )
        _ = try await run.propose(type: .writing)
        let brief = try #require(tuner.requests.first?.messages.last?.content)
        #expect(brief.contains("Replies run too long") && brief.contains("max_tokens default → 900"))
        #expect(!brief.contains("Someone else's cause"))
        #expect(!brief.contains("77") && !brief.contains("99"))
        #expect(tuner.requests.first?.messages.first?.content.contains("\"cause\"") == true)
    }

    @Test func approvingOrRejectingDecidesTheAttempt() async throws {
        let stores = try MinionsStores.inMemory()
        let tuner = RepliesModel([
            #"{"field": "temperature", "value": 0.2, "cause": "Too random.", "rationale": "r"}"#
        ])
        let run = TuningRun(
            tuner: tuner,
            target: RepliesModel(["OK"]),
            modelID: "scripted",
            profiles: stores.modelProfiles,
            proposals: stores.tuning,
            benchStores: nil,
            repeats: 1,
            memory: stores.memory
        )
        _ = try await run.propose(type: .general)
        // A winning proposal is pending in both places; approving decides both.
        var won = proposal(.pending)
        won.taskType = .general
        try await stores.tuning.insert(won)
        try await TuningRun.remember(won, cause: "Too random.", proposer: "t", memory: stores.memory)
        _ = try await TuningDecision.approve(
            won.id,
            proposals: stores.tuning,
            profiles: stores.modelProfiles,
            memory: stores.memory
        )
        let general = ImprovementScope.model(id: "scripted", taskType: "general")
        let entry = try #require(try await stores.memory.memory(scope: general, limit: 10).first)
        #expect(entry.hypothesis.status == .confirmed)
        #expect(entry.attempts.first { $0.id == won.id }?.decision == .accepted)

        var lost = proposal(.pending)
        lost.change = TunerChange(knob: .topK, value: .number(30))
        try await stores.tuning.insert(lost)
        try await TuningRun.remember(lost, cause: "Rambles.", proposer: "t", memory: stores.memory)
        _ = try await TuningDecision.reject(lost.id, proposals: stores.tuning, memory: stores.memory)
        let rambles = try #require(
            try await stores.memory.memory(scope: general, limit: 10).first {
                $0.hypothesis.rootCause == "Rambles."
            }
        )
        #expect(rambles.attempts.first?.decision == .rejected)
        // Proposals from before the memory decide as before.
        let old = proposal(.pending, base: GenerationSettings(temperature: 0.6))
        try await stores.tuning.insert(old)
        _ = try await TuningDecision.reject(old.id, proposals: stores.tuning, memory: stores.memory)
    }
}
