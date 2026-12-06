import Foundation
import MinionsCore
import MinionsEngine

/// SE-001c (Improve ▸ Memory): the improvement memory as the user reads it — each cause with
/// its attempts, what they measured and what was decided, and the problems mined from real
/// tasks. Held-out results are shown here: the user is the measure (proposers never see them).
public struct ImprovementMemoryOverview: Equatable, Sendable {
    public struct Attempt: Equatable, Sendable, Identifiable {
        public var id: UUID
        public var change: String
        /// "1 → 3 of 3 passed; expected to fix 2, fixed 1; held-out 2 of 2"
        public var result: String
        public var decision: String
        public var date: Date
    }

    public struct Cause: Equatable, Sendable, Identifiable {
        public var id: UUID
        public var title: String
        public var status: String
        public var attempts: [Attempt]
    }

    public struct Problem: Equatable, Sendable, Identifiable {
        public var id: String { kind.rawValue }
        public var kind: ProblemKind
        public var label: String
        public var tasks: Int
        /// "1 task, 5 times"
        public var detail: String
    }

    public var causes: [Cause]
    public var problems: [Problem]

    public var isEmpty: Bool { causes.isEmpty && problems.isEmpty }

    public init(entries: [ImprovementMemoryEntry], evidence: [ImprovementEvidence]) {
        causes = entries.sorted { $0.hypothesis.updatedAt > $1.hypothesis.updatedAt }.map { entry in
            Cause(
                id: entry.hypothesis.id,
                title: entry.hypothesis.rootCause,
                status: Self.status(entry.hypothesis.status),
                attempts: entry.attempts.sorted { $0.createdAt > $1.createdAt }.map(Self.attempt)
            )
        }
        var tasks: [ProblemKind: Set<UUID>] = [:]
        var times: [ProblemKind: Int] = [:]
        for e in evidence {
            tasks[e.kind, default: []].insert(e.taskID)
            times[e.kind, default: 0] += e.count
        }
        problems = tasks.keys.map { kind in
            let n = tasks[kind]!.count
            let calls = times[kind]!
            var detail = "\(n) task\(n == 1 ? "" : "s")"
            if kind.perCall, calls > n { detail += ", \(calls) times" }
            return Problem(
                kind: kind,
                label: kind.phrase.prefix(1).uppercased() + kind.phrase.dropFirst(),
                tasks: n,
                detail: detail
            )
        }
        .sorted {
            ($0.tasks, times[$0.kind]!, $1.kind.rawValue) > ($1.tasks, times[$1.kind]!, $0.kind.rawValue)
        }
    }

    static func status(_ status: HypothesisStatus) -> String {
        switch status {
        case .open: "Open"
        case .confirmed: "Confirmed"
        case .refuted: "Refuted"
        case .retired: "Retired"
        }
    }

    static func attempt(_ a: ImprovementAttemptRecord) -> Attempt {
        let o = a.observed
        var result = "\(o.basePassed) → \(o.passed) of \(o.total) passed"
        if !a.prediction.expectFixed.isEmpty {
            result += "; expected to fix \(a.prediction.expectFixed.count), fixed \(o.fixed.count)"
        } else if !o.fixed.isEmpty {
            result += "; fixed \(o.fixed.count)"
        }
        if !o.broken.isEmpty { result += "; broke \(o.broken.count)" }
        if let held = o.heldOutPassed, let of = o.heldOutTotal, of > 0 {
            result += "; held-out \(held) of \(of)"
        }
        let decision =
            switch a.decision {
            case .accepted: "Accepted"
            case .rejected: "Rejected"
            case .pending: "Waiting for you"
            case .discarded: o.passed > o.basePassed ? "Not kept" : "Did not help"
            }
        return Attempt(id: a.id, change: a.change, result: result, decision: decision, date: a.createdAt)
    }
}
