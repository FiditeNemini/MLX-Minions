import Foundation
import MinionsCore

// self-improve (D-043): the generator / verifier / coach loop from Stanford CS329A as the user
// asked for it. The generator is the agent being improved; the verifier grades its answers
// against the agent's answer key and never edits anything; the coach writes one candidate change
// beside the live instructions and never sees the answer key. Nothing applies itself: `improve`
// returns a proposal, and the user accepts it as a new version of the agent (level 2). Level 3
// is the same loop run up to 10 rounds, still ending in the user's decision.

/// One row of an agent's answer key: an input and the answer the user would give.
public struct AnswerKeyCase: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var input: String
    public var expected: String

    public init(id: UUID = UUID(), input: String, expected: String) {
        self.id = id
        self.input = input
        self.expected = expected
    }

    public static let maxCases = 50
    public static let maxBytes = 4096

    public static func validate(_ cases: [AnswerKeyCase]) throws(ImprovementError) {
        guard !cases.isEmpty else { throw .invalid("Add at least one case to the answer key.") }
        guard cases.count <= maxCases else {
            throw .invalid("An answer key holds at most \(maxCases) cases.")
        }
        for (n, c) in cases.enumerated() {
            let input = c.input.trimmingCharacters(in: .whitespacesAndNewlines)
            let expected = c.expected.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !input.isEmpty, !expected.isEmpty else {
                throw .invalid("Case \(n + 1) needs both an input and an expected answer.")
            }
            guard input.utf8.count <= maxBytes, expected.utf8.count <= maxBytes else {
                throw .invalid("Case \(n + 1) is over \(maxBytes / 1024) KiB.")
            }
        }
    }
}

/// The verifier's verdict on one answer.
public struct CaseGrade: Codable, Hashable, Sendable {
    public var caseID: UUID
    public var answer: String
    public var pass: Bool
    public var reason: String

    public init(caseID: UUID, answer: String, pass: Bool, reason: String) {
        self.caseID = caseID
        self.answer = answer
        self.pass = pass
        self.reason = reason
    }
}

/// One version of the instructions run over the whole answer key.
public struct EvaluationRun: Codable, Hashable, Sendable {
    public var instructions: String
    public var grades: [CaseGrade]

    public init(instructions: String, grades: [CaseGrade]) {
        self.instructions = instructions
        self.grades = grades
    }

    public var passed: Int { grades.filter(\.pass).count }
    public var total: Int { grades.count }
}

/// The coach's proposal: one change, and the complete instructions with it.
public struct CoachCandidate: Codable, Hashable, Sendable {
    public var change: String
    public var instructions: String
    /// SE-001: the root cause the Coach names (nil: it didn't say).
    public var cause: String?
    /// SE-001: the failed cases it expects the change to fix, said before any measuring.
    public var expectFixed: [UUID]?

    public init(change: String, instructions: String, cause: String? = nil, expectFixed: [UUID]? = nil) {
        self.change = change
        self.instructions = instructions
        self.cause = cause
        self.expectFixed = expectFixed
    }
}

public struct ImprovementRound: Hashable, Sendable {
    public var candidate: CoachCandidate
    public var run: EvaluationRun
    /// SE-001c: which round of the loop (1-based); candidates of one round share a base. 0 means
    /// one candidate per round, in order.
    public var round: Int

    public init(candidate: CoachCandidate, run: EvaluationRun, round: Int = 0) {
        self.candidate = candidate
        self.run = run
        self.round = round
    }
}

public struct ImprovementResult: Hashable, Sendable {
    public var baseline: EvaluationRun
    public var rounds: [ImprovementRound]
    /// The highest-scoring round that beats the baseline; nil when nothing did.
    public var best: ImprovementRound?

    public init(baseline: EvaluationRun, rounds: [ImprovementRound], best: ImprovementRound?) {
        self.baseline = baseline
        self.rounds = rounds
        self.best = best
    }
}

public enum ImprovementError: Error, Equatable, Sendable, LocalizedError {
    case invalid(String)
    case coach(String)

    public var errorDescription: String? {
        switch self {
        case .invalid(let why): why
        case .coach(let why): "The coach's proposal couldn't be used: \(why)"
        }
    }
}

/// What the loop reports as it goes (content-free).
public enum ImprovementProgress: Sendable, Equatable {
    case evaluating(version: String, done: Int, of: Int)
    case coaching(round: Int)
}

public struct ImprovementLoop: Sendable {
    public static let maxRounds = 10
    /// SE-001c: Coach candidates per round, each measured.
    public static let maxCandidates = 3

    let model: any ChatModel
    let verifierInstructions: String
    let coachInstructions: String
    let modelID: String?
    /// p8-skills (RT-018): text that follows the instructions in the generator's system prompt as
    /// it does in a real task (the agent's skills). Fixed: the coach edits only the instructions.
    let context: String

    public init(
        model: any ChatModel,
        verifierInstructions: String,
        coachInstructions: String,
        modelID: String? = nil,
        context: String = ""
    ) {
        self.context = context
        self.model = model
        self.verifierInstructions = verifierInstructions
        self.coachInstructions = coachInstructions
        self.modelID = modelID
    }

    // MARK: Generator + verifier

    public func evaluate(
        instructions: String,
        cases: [AnswerKeyCase],
        label: String = "current",
        progress: @Sendable (ImprovementProgress) -> Void = { _ in }
    ) async throws -> EvaluationRun {
        try AnswerKeyCase.validate(cases)
        var grades: [CaseGrade] = []
        for (n, c) in cases.enumerated() {
            try Task.checkCancellation()
            progress(.evaluating(version: label, done: n, of: cases.count))
            // The generator answers as the agent, without tools: the answer key tests what it says.
            let system = context.isEmpty ? instructions : instructions + "\n\n" + context
            let answer = try await text(system: system, user: c.input, maxTokens: 1024)
            let verdict = try await text(
                system: verifierInstructions,
                user: """
                    Input:
                    \(c.input)

                    Expected answer (from the answer key):
                    \(c.expected)

                    Answer to grade:
                    \(answer)

                    Reply with JSON only: {"pass": true or false, "reason": "..."}
                    """,
                maxTokens: 400
            )
            let (pass, reason) = Self.verdict(verdict)
            grades.append(CaseGrade(caseID: c.id, answer: answer, pass: pass, reason: reason))
        }
        progress(.evaluating(version: label, done: cases.count, of: cases.count))
        return EvaluationRun(instructions: instructions, grades: grades)
    }

    static func verdict(_ text: String) -> (Bool, String) {
        guard let object = ToolCallRepair.lenientObject(text), let pass = object["pass"] as? Bool else {
            return (false, "The verifier's reply couldn't be read.")
        }
        let reason = (object["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (pass, String((reason.isEmpty ? (pass ? "Passed." : "Failed.") : reason).prefix(1000)))
    }

    // MARK: Lessons (SE-001c, D-100)

    /// Up to five short lessons condensed from an agent's memory digest, for the user to keep or
    /// discard. `causes` are the memory's root causes, numbered in the prompt so lessons can cite
    /// them. Never sees held-out results (the digest doesn't hold them).
    /// `causes` are the citable ones (open or confirmed); `ruledOut` (refuted) are shown so the
    /// model knows them, but a lesson can't cite them, and a lesson citing nothing is dropped.
    public func draftLessons(memory: String, causes: [String], ruledOut: [String] = []) async throws
        -> [DraftedLesson]
    {
        guard !memory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ImprovementError.coach("there is nothing in the memory to learn from yet")
        }
        let numbered = causes.enumerated().map { "\($0.offset + 1). \($0.element.prefix(300))" }
            .joined(separator: "\n")
        let reply = try await text(
            system: LessonDraft.instructions,
            user: """
                Causes in the records (cite them by number):
                \(numbered.isEmpty ? "none named" : numbered)

                Ruled out (they did not explain the failures; never advice, never cited):
                \(ruledOut.isEmpty ? "none" : ruledOut.map { "- " + $0.prefix(300) }.joined(separator: "\n"))

                The records:
                <<<
                \(memory)
                >>>
                """,
            maxTokens: 2048
        )
        let lessons = LessonDraft.parse(reply, causes: causes)
        guard !lessons.isEmpty else { throw ImprovementError.coach("the reply had no lessons") }
        return lessons
    }

    // MARK: Coach

    /// One candidate from the failures of `run`. The coach sees the inputs, the answers and the
    /// verifier's reasons, never the expected answers (it can't copy the key into the agent).
    public func propose(
        instructions: String,
        run: EvaluationRun,
        cases: [AnswerKeyCase],
        history: [String] = [],
        memory: String = "",
        evidence: String = "",
        sameRound: [String] = []
    ) async throws -> CoachCandidate {
        let inputs = Dictionary(uniqueKeysWithValues: cases.map { ($0.id, $0.input) })
        let failures = run.grades.filter { !$0.pass }
        guard !failures.isEmpty else { throw ImprovementError.coach("every case already passes") }
        let listing = failures.enumerated().map { n, g in
            """
            \(n + 1). Input: \(inputs[g.caseID] ?? "")
               Answer given: \(g.answer.prefix(1500))
               Why it failed: \(g.reason)
            """
        }.joined(separator: "\n")
        let tried =
            history.isEmpty
            ? ""
            : "\n\nChanges already tried that did not help:\n"
                + history.map { "- " + $0 }.joined(separator: "\n")
        // SE-001: what earlier runs on this agent learned (never held-out results).
        let learned =
            memory.isEmpty
            ? ""
            : "\n\nWhat earlier improvement runs on this agent found (don't repeat what did not help):\n"
                + memory
        // SE-002: problems in the agent's real tasks (labels and counts, no task content).
        let seen =
            evidence.isEmpty
            ? ""
            : "\n\nProblems seen in this agent's real tasks (consider whether the instructions cause them):\n"
                + evidence
        // SE-001c: siblings in this round, so the next candidate tries something else.
        let siblings =
            sameRound.isEmpty
            ? ""
            : "\n\nAlready proposed this round (give a different change):\n"
                + sameRound.map { "- " + $0 }.joined(separator: "\n")
        let reply = try await text(
            system: coachInstructions,
            user: """
                Current instructions:
                <<<
                \(instructions)
                >>>

                Cases it failed (\(failures.count) of \(run.total)):
                \(listing)\(tried)\(learned)\(seen)\(siblings)

                Reply with JSON only: {"cause": "the root cause of these failures, one sentence", \
                "change": "what you changed, one sentence", "expect_fixed": [numbers of the failed cases \
                above this change should fix], "instructions": "the complete new instructions"}
                """,
            maxTokens: 4096
        )
        guard let object = ToolCallRepair.lenientObject(reply),
            let change = (object["change"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            let raw = object["instructions"] as? String
        else { throw ImprovementError.coach("the reply wasn't the JSON asked for") }
        let new = Self.withoutMarkers(raw)
        guard !change.isEmpty else { throw ImprovementError.coach("it didn't say what it changed") }
        guard !new.isEmpty else { throw ImprovementError.coach("the instructions were empty") }
        guard new != instructions.trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw ImprovementError.coach("it changed nothing")
        }
        guard new.utf8.count <= TaskLimits.maxInstructionsBytes else {
            throw ImprovementError.coach("the instructions are too long")
        }
        // Optional and lenient: small models often leave these out.
        let cause = (object["cause"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let numbers = (object["expect_fixed"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue } ?? []
        let expected = Array(
            Set(numbers.filter { (1...failures.count).contains($0) }.map { failures[$0 - 1].caseID })
        )
        .sorted { a, b in
            (failures.firstIndex { $0.caseID == a } ?? 0) < (failures.firstIndex { $0.caseID == b } ?? 0)
        }
        return CoachCandidate(
            change: String(change.prefix(500)),
            instructions: new,
            cause: cause.flatMap { $0.isEmpty ? nil : String($0.prefix(500)) },
            expectFixed: expected
        )
    }

    /// Small models echo the prompt's `<<<` / `>>>` framing back as part of the instructions.
    static func withoutMarkers(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !["<<<", ">>>"].contains($0.trimmingCharacters(in: .whitespaces)) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: The loop

    /// Measures the live instructions, then up to `maxRounds` candidates, each built on the best
    /// so far (one change at a time). Stops early when every case passes. Applies nothing.
    public func improve(
        instructions: String,
        cases: [AnswerKeyCase],
        maxRounds: Int,
        memory: String = "",
        evidence: String = "",
        candidates: Int = 1,
        refuted: [String] = [],
        progress: @Sendable (ImprovementProgress) -> Void = { _ in }
    ) async throws -> ImprovementResult {
        let rounds = min(max(maxRounds, 1), Self.maxRounds)
        let perRound = min(max(candidates, 1), Self.maxCandidates)
        let baseline = try await evaluate(
            instructions: instructions,
            cases: cases,
            label: "current",
            progress: progress
        )
        var result = ImprovementResult(baseline: baseline, rounds: [], best: nil)
        var bestRun = baseline
        var tried: [String] = []
        var refusedKeys = Set(refuted.map(ImprovementMemory.key))
        for round in 1...rounds where bestRun.passed < bestRun.total {
            try Task.checkCancellation()
            progress(.coaching(round: round))
            // Ask up to `perRound` times; the selector drops refuted changes and repeats before
            // they cost an evaluation.
            var proposed: [CoachCandidate] = []
            var asked: [String] = []
            var failure: ImprovementError?
            for _ in 0..<perRound {
                do {
                    let candidate = try await propose(
                        instructions: bestRun.instructions,
                        run: bestRun,
                        cases: cases,
                        history: tried,
                        memory: memory,
                        evidence: evidence,
                        sameRound: asked
                    )
                    asked.append(candidate.change)
                    if Self.screen(candidate, refused: refusedKeys, siblings: proposed) {
                        proposed.append(candidate)
                    }
                } catch let error as ImprovementError {
                    failure = error
                    break
                }
            }
            guard !proposed.isEmpty else {
                // Nothing usable this round; what was found so far stands.
                if result.rounds.isEmpty {
                    throw failure ?? ImprovementError.coach("every change it proposed had already failed")
                }
                break
            }
            var roundBest: ImprovementRound?
            for (index, candidate) in proposed.enumerated() {
                let run = try await evaluate(
                    instructions: candidate.instructions,
                    cases: cases,
                    label: perRound == 1 ? "candidate \(round)" : "candidate \(round).\(index + 1)",
                    progress: progress
                )
                let entry = ImprovementRound(candidate: candidate, run: run, round: round)
                result.rounds.append(entry)
                refusedKeys.insert(ImprovementMemory.key(candidate.change))
                if run.passed > (roundBest?.run.passed ?? bestRun.passed) {
                    if let previous = roundBest { tried.append(previous.candidate.change) }
                    roundBest = entry
                } else {
                    tried.append(candidate.change)
                }
            }
            if let roundBest {
                bestRun = roundBest.run
                result.best = roundBest
            }
        }
        return result
    }

    /// SE-001c's selector: a candidate survives unless its change matches one already refuted or
    /// tried, or it repeats a sibling's instructions.
    static func screen(_ candidate: CoachCandidate, refused: Set<String>, siblings: [CoachCandidate]) -> Bool
    {
        guard !refused.contains(ImprovementMemory.key(candidate.change)) else { return false }
        let mine = candidate.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        return !siblings.contains { $0.instructions.trimmingCharacters(in: .whitespacesAndNewlines) == mine }
    }

    /// SE-006: a candidate from elsewhere (the Improver's proposal), measured against the live
    /// instructions as one round. Best only if it passes more; nothing is applied.
    public func measure(
        _ candidate: CoachCandidate,
        against instructions: String,
        cases: [AnswerKeyCase],
        progress: @Sendable (ImprovementProgress) -> Void = { _ in }
    ) async throws -> ImprovementResult {
        let baseline = try await evaluate(
            instructions: instructions,
            cases: cases,
            label: "current",
            progress: progress
        )
        let run = try await evaluate(
            instructions: candidate.instructions,
            cases: cases,
            label: "proposal",
            progress: progress
        )
        let round = ImprovementRound(candidate: candidate, run: run)
        return ImprovementResult(
            baseline: baseline,
            rounds: [round],
            best: run.passed > baseline.passed ? round : nil
        )
    }

    private func text(system: String, user: String, maxTokens: Int) async throws -> String {
        let request = GenerationRequest(
            messages: [ChatMessage(role: .system, content: system), ChatMessage(role: .user, content: user)],
            maxTokens: maxTokens,
            temperature: 0.2,
            enableThinking: false,
            modelID: modelID
        )
        var out = ""
        for try await event in model.generate(request) {
            if case .text(let piece) = event { out += piece }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Storage

/// A version of an agent's instructions: the history the coach's changes are kept in.
public struct AgentVersion: Codable, Hashable, Identifiable, Sendable {
    public var agentID: UUID
    public var version: Int
    public var instructions: String
    /// What changed and why (the coach's sentence, or "First version").
    public var change: String
    /// The answer-key score it had when accepted.
    public var passed: Int?
    public var total: Int?
    public var createdAt: Date
    public var id: String { "\(agentID.uuidString)-\(version)" }

    public init(
        agentID: UUID,
        version: Int,
        instructions: String,
        change: String,
        passed: Int?,
        total: Int?,
        createdAt: Date
    ) {
        self.agentID = agentID
        self.version = version
        self.instructions = instructions
        self.change = change
        self.passed = passed
        self.total = total
        self.createdAt = createdAt
    }
}

public struct AgentVersionDraft: Sendable {
    public var agentID: UUID
    public var instructions: String
    public var change: String
    public var passed: Int?
    public var total: Int?

    public init(agentID: UUID, instructions: String, change: String, passed: Int? = nil, total: Int? = nil) {
        self.agentID = agentID
        self.instructions = instructions
        self.change = change
        self.passed = passed
        self.total = total
    }
}

/// Answer keys and agent versions (self-improve). Versions are append-only.
public protocol ImprovementStore: Sendable {
    func answerKey(agentID: UUID) async throws -> [AnswerKeyCase]
    /// Validates (`AnswerKeyCase.validate`) unless `cases` is empty, which clears the key.
    func saveAnswerKey(agentID: UUID, cases: [AnswerKeyCase]) async throws
    /// Newest first.
    func versions(agentID: UUID) async throws -> [AgentVersion]
    /// Takes the next version number for the agent.
    func addVersion(_ draft: AgentVersionDraft) async throws -> AgentVersion
}
