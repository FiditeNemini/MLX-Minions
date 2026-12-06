import Foundation
import MinionsCore

// SE-001 (D-082): improvement memory, after Self-Improvement Memory (arXiv 2611.18856). What the
// improvers tried, grouped by root-cause hypothesis: each attempt keeps the change, what was
// predicted before measuring, what was measured, the user's decision and where it came from.
// Proposers read a bounded digest; held-out results never reach them (see `digest`).

/// Whose memory an entry is.
public enum ImprovementScope: Codable, Hashable, Sendable {
    case agent(UUID)
    /// A model's settings for one task type (the Tuner, next slice).
    case model(id: String, taskType: String)
    case global

    public var kind: String {
        switch self {
        case .agent: "agent"
        case .model: "model"
        case .global: "global"
        }
    }

    public var key: String {
        switch self {
        case .agent(let id): id.uuidString
        case .model(let id, let taskType): "\(id)|\(taskType)"
        case .global: ""
        }
    }

    public init?(kind: String, key: String) {
        switch kind {
        case "agent":
            guard let id = UUID(uuidString: key) else { return nil }
            self = .agent(id)
        case "model":
            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return nil }
            self = .model(id: parts[0], taskType: parts[1])
        case "global": self = .global
        default: return nil
        }
    }
}

/// What an attempt changed.
public enum ImprovementTarget: String, Codable, CaseIterable, Sendable {
    case instructions, skill, toolset, modelSettings, harnessSetting
}

public enum HypothesisStatus: String, Codable, CaseIterable, Sendable {
    /// Proposed; nothing accepted for it yet.
    case open
    /// An attempt for it was accepted.
    case confirmed
    /// The user (later: the evidence) says it was wrong.
    case refuted
    /// No longer relevant.
    case retired
}

public enum ImprovementDecision: String, Codable, CaseIterable, Sendable {
    /// Measured best, waiting for the user.
    case pending
    case accepted
    case rejected
    /// Didn't beat what it built on; never offered.
    case discarded
}

/// What the proposer expected, written before any measuring.
public struct ImprovementPrediction: Codable, Hashable, Sendable {
    /// Cases (by id) it expected to fix.
    public var expectFixed: [UUID]

    public init(expectFixed: [UUID] = []) { self.expectFixed = expectFixed }
}

/// What was measured, against the version the attempt built on.
public struct ImprovementObservation: Codable, Hashable, Sendable {
    public var basePassed: Int
    public var passed: Int
    public var total: Int
    public var fixed: [UUID]
    public var broken: [UUID]
    /// The user's measure only: kept out of every proposer's input.
    public var heldOutPassed: Int?
    public var heldOutTotal: Int?

    public init(
        basePassed: Int,
        passed: Int,
        total: Int,
        fixed: [UUID],
        broken: [UUID],
        heldOutPassed: Int? = nil,
        heldOutTotal: Int? = nil
    ) {
        self.basePassed = basePassed
        self.passed = passed
        self.total = total
        self.fixed = fixed
        self.broken = broken
        self.heldOutPassed = heldOutPassed
        self.heldOutTotal = heldOutTotal
    }
}

/// Where an attempt came from.
public struct ImprovementProvenance: Codable, Hashable, Sendable {
    public var proposerModel: String
    public var workerModel: String
    /// "answer key", a benchmark suite's name, …
    public var evaluation: String
    public var round: Int

    public init(proposerModel: String, workerModel: String, evaluation: String, round: Int = 0) {
        self.proposerModel = proposerModel
        self.workerModel = workerModel
        self.evaluation = evaluation
        self.round = round
    }
}

public struct ImprovementHypothesis: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var scope: ImprovementScope
    public var rootCause: String
    public var status: HypothesisStatus
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        scope: ImprovementScope,
        rootCause: String,
        status: HypothesisStatus,
        updatedAt: Date
    ) {
        self.id = id
        self.scope = scope
        self.rootCause = rootCause
        self.status = status
        self.updatedAt = updatedAt
    }
}

/// One stored attempt.
public struct ImprovementAttemptRecord: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var target: ImprovementTarget
    public var change: String
    public var prediction: ImprovementPrediction
    public var observed: ImprovementObservation
    public var decision: ImprovementDecision
    public var provenance: ImprovementProvenance
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        target: ImprovementTarget = .instructions,
        change: String,
        prediction: ImprovementPrediction,
        observed: ImprovementObservation,
        decision: ImprovementDecision,
        provenance: ImprovementProvenance = ImprovementProvenance(
            proposerModel: "",
            workerModel: "",
            evaluation: ""
        ),
        createdAt: Date
    ) {
        self.id = id
        self.target = target
        self.change = change
        self.prediction = prediction
        self.observed = observed
        self.decision = decision
        self.provenance = provenance
        self.createdAt = createdAt
    }
}

/// An attempt to store; its hypothesis is found (by `ImprovementMemory.key`) or made.
public struct NewImprovementAttempt: Hashable, Sendable {
    /// The attempt's id when the caller links it to something (a Tuner proposal's id); else new.
    public var id: UUID?
    public var scope: ImprovementScope
    public var rootCause: String
    public var target: ImprovementTarget
    public var change: String
    public var prediction: ImprovementPrediction
    public var observed: ImprovementObservation
    public var decision: ImprovementDecision
    public var provenance: ImprovementProvenance

    public init(
        scope: ImprovementScope,
        rootCause: String,
        target: ImprovementTarget,
        change: String,
        prediction: ImprovementPrediction,
        observed: ImprovementObservation,
        decision: ImprovementDecision,
        provenance: ImprovementProvenance,
        id: UUID? = nil
    ) {
        self.id = id
        self.scope = scope
        self.rootCause = rootCause
        self.target = target
        self.change = change
        self.prediction = prediction
        self.observed = observed
        self.decision = decision
        self.provenance = provenance
    }
}

/// A hypothesis with its attempts, newest first.
public struct ImprovementMemoryEntry: Hashable, Sendable {
    public var hypothesis: ImprovementHypothesis
    public var attempts: [ImprovementAttemptRecord]

    public init(hypothesis: ImprovementHypothesis, attempts: [ImprovementAttemptRecord]) {
        self.hypothesis = hypothesis
        self.attempts = attempts
    }
}

/// SE-006 (D-089): a change the Improver proposes for an agent. A card for the user, nothing more:
/// measuring it runs the answer key, and only the user's Accept changes the agent.
public enum ProposalStatus: String, Codable, CaseIterable, Sendable {
    case pending, measured, dismissed
}

public struct ImproverProposal: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var agentID: UUID
    public var cause: String
    public var change: String
    /// The agent's whole proposed instructions.
    public var instructions: String
    /// The task that proposed it, and the proposing agent's name.
    public var taskID: UUID?
    public var proposer: String
    public var status: ProposalStatus
    public var createdAt: Date
    /// D-099: the agent's finished tasks the proposal rests on (cited by the Improver). Older
    /// records have none.
    public var evidence: [UUID] = []

    enum CodingKeys: String, CodingKey {
        case id, agentID, cause, change, instructions, taskID, proposer, status, createdAt, evidence
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        agentID = try c.decode(UUID.self, forKey: .agentID)
        cause = try c.decode(String.self, forKey: .cause)
        change = try c.decode(String.self, forKey: .change)
        instructions = try c.decode(String.self, forKey: .instructions)
        taskID = try c.decodeIfPresent(UUID.self, forKey: .taskID)
        proposer = try c.decode(String.self, forKey: .proposer)
        status = try c.decode(ProposalStatus.self, forKey: .status)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        evidence = try c.decodeIfPresent([UUID].self, forKey: .evidence) ?? []
    }

    public init(
        id: UUID = UUID(),
        agentID: UUID,
        cause: String,
        change: String,
        instructions: String,
        taskID: UUID?,
        proposer: String,
        status: ProposalStatus = .pending,
        createdAt: Date = Date(),
        evidence: [UUID] = []
    ) {
        self.evidence = evidence
        self.id = id
        self.agentID = agentID
        self.cause = cause
        self.change = change
        self.instructions = instructions
        self.taskID = taskID
        self.proposer = proposer
        self.status = status
        self.createdAt = createdAt
    }

    public static let maxCauseBytes = 2000
    public static let maxInstructionsBytes = 16 * 1024
}

public protocol ImprovementMemoryStore: Sendable {
    /// Stores the attempts in one transaction; returns their ids in order.
    func record(_ attempts: [NewImprovementAttempt]) async throws -> [UUID]
    /// A pending attempt's decision, once. Accepting confirms its hypothesis.
    func decide(attemptID: UUID, _ decision: ImprovementDecision) async throws
    /// The scope's hypotheses, most recently updated first, each with its attempts.
    func memory(scope: ImprovementScope, limit: Int) async throws -> [ImprovementMemoryEntry]
    /// SE-002: stores mined evidence, one row per scope, kind and task (a later count replaces
    /// the earlier one). Returns how many rows were new.
    func addEvidence(_ evidence: [ImprovementEvidence]) async throws -> Int
    /// The scope's evidence, newest first.
    func evidence(scope: ImprovementScope, limit: Int) async throws -> [ImprovementEvidence]
    /// SE-006: the Improver's proposal cards.
    func addProposal(_ proposal: ImproverProposal) async throws
    /// An agent's proposals, newest first; nil status means all.
    func proposals(agentID: UUID, status: ProposalStatus?) async throws -> [ImproverProposal]
    func setProposalStatus(id: UUID, _ status: ProposalStatus) async throws
    /// D-099: Feedback reports the user shared with the Improver, newest first.
    func addFeedback(_ note: FeedbackNote) async throws
    func feedback(limit: Int) async throws -> [FeedbackNote]
    func deleteFeedback(id: UUID) async throws
    /// D-100: lessons condensed from a scope's memory, newest first; nil status means all.
    func addLessons(_ lessons: [ImprovementLesson]) async throws
    func lessons(scope: ImprovementScope, status: LessonStatus?) async throws -> [ImprovementLesson]
    func setLessonStatus(id: UUID, _ status: LessonStatus) async throws
    /// SE-004 (D-102): the user's verdict on a task as a training example; nil clears it.
    func setTraceVerdict(taskID: UUID, _ verdict: TraceVerdict?) async throws
    /// Every recorded verdict, by task.
    func traceVerdicts() async throws -> [UUID: TraceVerdict]
}

public enum ImprovementMemory {
    public static let maxTextBytes = 2000
    /// About 1,500 tokens: room for the rest of the Coach's prompt on a small model.
    public static let maxDigestBytes = 6000

    /// Causes compare case-, space- and end-punctuation-insensitively.
    public static func key(_ cause: String) -> String {
        cause.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?;:,").union(.whitespaces))
    }

    /// One attempt per round of an Improve run, each measured against the best version before
    /// it (what the Coach built on). The best round waits for the user; the others didn't beat
    /// their base and are discarded.
    public static func attempts(
        from result: ImprovementResult,
        scope: ImprovementScope,
        provenance: ImprovementProvenance
    ) -> [NewImprovementAttempt] {
        var base = result.baseline
        var out: [NewImprovementAttempt] = []
        // SE-001c: candidates of one round (same `round`, not 0) were all built on one base.
        var index = 0
        let rounds = result.rounds
        while index < rounds.count {
            var group = [rounds[index]]
            var next = index + 1
            if rounds[index].round != 0 {
                while next < rounds.count, rounds[next].round == rounds[index].round {
                    group.append(rounds[next])
                    next += 1
                }
            }
            var nextBase = base
            for (offset, round) in group.enumerated() {
                let before = Dictionary(
                    base.grades.map { ($0.caseID, $0.pass) },
                    uniquingKeysWith: { a, _ in a }
                )
                let fixed = round.run.grades.filter { $0.pass && before[$0.caseID] == false }.map(\.caseID)
                let broken = round.run.grades.filter { !$0.pass && before[$0.caseID] == true }.map(\.caseID)
                let cause = round.candidate.cause?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                var from = provenance
                from.round = round.round != 0 ? round.round : index + offset + 1
                out.append(
                    NewImprovementAttempt(
                        scope: scope,
                        rootCause: cause.isEmpty ? round.candidate.change : cause,
                        target: .instructions,
                        change: round.candidate.change,
                        prediction: ImprovementPrediction(expectFixed: round.candidate.expectFixed ?? []),
                        observed: ImprovementObservation(
                            basePassed: base.passed,
                            passed: round.run.passed,
                            total: round.run.total,
                            fixed: fixed,
                            broken: broken
                        ),
                        decision: result.best == round ? .pending : .discarded,
                        provenance: from
                    )
                )
                if round.run.passed > nextBase.passed { nextBase = round.run }
            }
            base = nextBase
            index = next
        }
        return out
    }

    /// SE-001c: the changes the memory says to screen out (keys): every attempt under a refuted
    /// cause, attempts the user rejected, and attempts that didn't beat their base.
    public static func refutedChanges(_ entries: [ImprovementMemoryEntry]) -> [String] {
        var out: [String] = []
        for entry in entries {
            for attempt in entry.attempts {
                let flat =
                    attempt.decision == .discarded && attempt.observed.passed <= attempt.observed.basePassed
                if entry.hypothesis.status == .refuted || attempt.decision == .rejected || flat {
                    out.append(key(attempt.change))
                }
            }
        }
        return out
    }

    /// What earlier runs learned, for a proposer's prompt: causes newest first, each attempt's
    /// change, its measured result and the decision. Never held-out results. Bounded.
    /// D-100: the scope's kept lessons first, then its records, within `maxDigestBytes`. The one
    /// place proposers (Coach, Improver, Tuner) get the memory from.
    public static func digest(scope: ImprovementScope, memory: any ImprovementMemoryStore, limit: Int)
        async throws -> String
    {
        digest(
            try await memory.memory(scope: scope, limit: limit),
            lessons: try await memory.lessons(scope: scope, status: .kept)
        )
    }

    public static func digest(_ entries: [ImprovementMemoryEntry], lessons: [ImprovementLesson] = [])
        -> String
    {
        var lines: [String] = []
        var bytes = 0
        if !lessons.isEmpty {
            var block = "Lessons kept by the user:"
            for lesson in lessons.prefix(LessonDraft.maxLessons) { block += "\n- " + lesson.text }
            block += "\nRecords:"
            lines.append(block)
            bytes += block.utf8.count + 1
        }
        for entry in entries.sorted(by: { $0.hypothesis.updatedAt > $1.hypothesis.updatedAt }) {
            var block = "- Cause: \(entry.hypothesis.rootCause.prefix(300))"
            if entry.hypothesis.status != .open { block += " (\(entry.hypothesis.status.rawValue))" }
            for attempt in entry.attempts.prefix(3) {
                let o = attempt.observed
                let verdict =
                    switch attempt.decision {
                    case .accepted: "accepted by the user"
                    case .rejected: "rejected by the user"
                    case .pending: "not decided"
                    case .discarded: o.passed > o.basePassed ? "not kept" : "did not help"
                    }
                var line =
                    "\n  Tried: \(attempt.change.prefix(300)) → \(o.basePassed) → \(o.passed) of \(o.total)"
                if !attempt.prediction.expectFixed.isEmpty {
                    line +=
                        ", expected to fix \(attempt.prediction.expectFixed.count), fixed \(o.fixed.count)"
                }
                if !o.broken.isEmpty { line += ", broke \(o.broken.count)" }
                block += line + "; \(verdict)."
            }
            guard bytes + block.utf8.count + 1 <= maxDigestBytes else { break }
            lines.append(block)
            bytes += block.utf8.count + 1
        }
        // Lessons and no records: no empty "Records:" heading.
        if lines.count == 1, !lessons.isEmpty { lines[0] = String(lines[0].dropLast("\nRecords:".count)) }
        return lines.joined(separator: "\n")
    }
}
