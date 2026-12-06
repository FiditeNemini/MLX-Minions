import Foundation
import MinionsCore

// SE-004 (D-102): a training dataset of verified successes, each labelled from the improvement
// memory. Only tasks a check confirmed are in it, never ones a model judged good: the user
// applied the task's changes through reviewed apply, or the user kept it as an example. Tasks
// the user rejected, tasks with a high risk flag, and tasks whose request contains a benchmark
// prompt (the fixed outside measure is never trained on) are left out, each with its reason.
// The file is chat-format JSON Lines (`messages` with OpenAI-style tool calls), ready for SFT.

/// The user's verdict on a task as a training example.
public enum TraceVerdict: String, Codable, CaseIterable, Sendable {
    case kept, rejected
}

/// A check that verified a task.
public enum TraceCheck: String, Codable, CaseIterable, Sendable {
    /// The user applied at least one of the task's changed files (reviewed apply).
    case changesApplied = "changes_applied"
    /// The user kept the task as a training example.
    case userKept = "user_kept"
}

/// Why a finished task is not in the dataset.
public enum TraceExclusion: String, Codable, CaseIterable, Sendable {
    case notCompleted = "not_completed"
    /// Completed, but no check confirmed it.
    case unverified
    case userRejected = "user_rejected"
    case highRiskFlag = "high_risk_flag"
    /// Its request contains a benchmark prompt.
    case benchmarkPrompt = "benchmark_prompt"
    /// No assistant turn was stored.
    case noTurns = "no_turns"
}

/// A cause from the improvement memory that a task is linked to.
public struct TraceCause: Codable, Hashable, Sendable {
    public var text: String
    /// The hypothesis status ("open", "confirmed", "refuted") or the proposal's status.
    public var status: String
    /// "evidence" (mined evidence linked to a hypothesis) or "proposal" (a card cited the task).
    public var via: String

    public init(text: String, status: String, via: String) {
        self.text = text
        self.status = status
        self.via = via
    }
}

/// What the improvement memory and the checks say about a task.
public struct TraceLabels: Codable, Hashable, Sendable {
    public var checks: [TraceCheck]
    /// Files the user applied (0 unless `changesApplied`).
    public var appliedFiles: Int
    /// Problems mined from the task (`ProblemKind` labels and counts), e.g. a refused call it
    /// recovered from.
    public var problems: [String: Int]
    public var causes: [TraceCause]
    /// Low-severity risk flags (`RiskKind` labels); high ones exclude the task.
    public var riskFlags: [String]

    public init(
        checks: [TraceCheck],
        appliedFiles: Int = 0,
        problems: [String: Int] = [:],
        causes: [TraceCause] = [],
        riskFlags: [String] = []
    ) {
        self.checks = checks
        self.appliedFiles = appliedFiles
        self.problems = problems
        self.causes = causes
        self.riskFlags = riskFlags
    }

    enum CodingKeys: String, CodingKey {
        case checks
        case appliedFiles = "applied_files"
        case problems, causes
        case riskFlags = "risk_flags"
    }
}

/// One chat message in the SFT format (OpenAI-style tool calls).
public struct TraceMessage: Codable, Hashable, Sendable {
    public struct Call: Codable, Hashable, Sendable {
        public struct Function: Codable, Hashable, Sendable {
            public var name: String
            public var arguments: String
        }
        public var id: String
        public var type: String
        public var function: Function

        public init(_ call: ToolCall) {
            id = call.id
            type = "function"
            function = Function(name: call.name, arguments: call.argumentsJSON)
        }
    }

    public var role: String
    public var content: String
    public var toolCalls: [Call]?
    public var toolCallID: String?

    public init(role: String, content: String, toolCalls: [Call]? = nil, toolCallID: String? = nil) {
        self.role = role
        self.content = content
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
    }

    enum CodingKeys: String, CodingKey {
        case role, content
        case toolCalls = "tool_calls"
        case toolCallID = "tool_call_id"
    }
}

/// One line of the dataset.
public struct TraceRecord: Codable, Hashable, Sendable {
    public static let schema = "minions.trace.v1"

    public struct Meta: Codable, Hashable, Sendable {
        public var taskID: UUID
        public var parentID: UUID?
        public var agent: String?
        public var model: String?
        public var taskType: TaskType
        public var finishedAt: Date?
        /// Messages that carried images; the images themselves are not in the file.
        public var imagesLeftOut: Int

        enum CodingKeys: String, CodingKey {
            case taskID = "task_id"
            case parentID = "parent_id"
            case agent, model
            case taskType = "task_type"
            case finishedAt = "finished_at"
            case imagesLeftOut = "images_left_out"
        }
    }

    public var schema: String
    public var messages: [TraceMessage]
    public var meta: Meta
    public var labels: TraceLabels

    /// One line of JSON (no trailing newline), keys sorted, ISO 8601 dates.
    public func line() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }
}

/// What one task came to: a record, or the reason it was left out.
public enum TraceAssessment: Hashable, Sendable {
    case included(TraceRecord)
    case excluded(TraceExclusion)
}

/// What a build found: the records, oldest first, and how many tasks were left out and why.
public struct TraceReport: Sendable {
    public var records: [TraceRecord]
    public var excluded: [TraceExclusion: Int]
    /// Every task looked at, with its outcome (newest first), for listing.
    public var tasks: [(task: TaskRecord, verdict: TraceVerdict?, exclusion: TraceExclusion?)]
}

public enum TraceDataset {
    /// Shortest benchmark prompt that counts for the contamination check (shorter ones, like
    /// "What is 17 multiplied by 23?", would match innocent requests; they are compared whole).
    static let containsThreshold = 80

    /// The benchmark prompts, normalised (`normalise`).
    public static let benchmarkPrompts: [String] = BenchCase.all.map { normalise($0.prompt) }

    /// Lower case, whitespace runs collapsed, trimmed.
    static func normalise(_ text: String) -> String {
        text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// True when the request is a benchmark prompt or contains a long one.
    public static func isBenchmark(_ request: String, prompts: [String] = benchmarkPrompts) -> Bool {
        let request = normalise(request)
        return prompts.contains { prompt in
            request == prompt || (prompt.count >= containsThreshold && request.contains(prompt))
        }
    }

    /// Files the user applied from this task (sum of finished, ok `changes_applied` entries).
    static func appliedFiles(_ audit: [AuditEntry]) -> Int {
        audit.reduce(0) { sum, entry in
            guard entry.action == .changesApplied, entry.outcome == .ok,
                case .string("finished")? = entry.detail.values["phase"],
                case .int(let n)? = entry.detail.values["applied"]
            else { return sum }
            return sum + Int(max(0, n))
        }
    }

    /// Decides one task. Pure: everything it needs is passed in. `causes` are the memory's causes
    /// already linked to this task.
    public static func assess(
        detail: TaskDetail,
        audit: [AuditEntry],
        verdict: TraceVerdict?,
        causes: [TraceCause] = [],
        prompts: [String] = benchmarkPrompts
    ) -> TraceAssessment {
        let task = detail.task
        guard task.state == .completed else { return .excluded(.notCompleted) }
        if verdict == .rejected { return .excluded(.userRejected) }
        let applied = appliedFiles(audit)
        var checks: [TraceCheck] = []
        if applied > 0 { checks.append(.changesApplied) }
        if verdict == .kept { checks.append(.userKept) }
        guard !checks.isEmpty else { return .excluded(.unverified) }
        let timeline = MonitorTimeline(detail: detail, audit: audit)
        if timeline.flags.contains(where: { $0.severity == .high }) { return .excluded(.highRiskFlag) }
        if isBenchmark(task.request, prompts: prompts) { return .excluded(.benchmarkPrompt) }
        guard detail.messages.contains(where: { $0.role == .assistant }) else { return .excluded(.noTurns) }

        var problems: [String: Int] = [:]
        for e in ProblemMiner.mine(agentID: task.agentID, tasks: [task], audit: audit) {
            problems[e.kind.rawValue, default: 0] += e.count
        }
        let low = Set(timeline.flags.filter { $0.severity == .low }.map(\.kind.rawValue)).sorted()
        let labels = TraceLabels(
            checks: checks,
            appliedFiles: applied,
            problems: problems,
            causes: causes,
            riskFlags: low
        )
        return .included(record(detail: detail, labels: labels))
    }

    /// The task's conversation as SFT messages. The system message is the agent's instructions
    /// as they were for the task and the loop's tool line; skills and a model profile's prompt
    /// addition are not recorded per task, so they are not in it.
    static func record(detail: TaskDetail, labels: TraceLabels) -> TraceRecord {
        let task = detail.task
        let instructions = task.agentSnapshot?.instructions ?? ""
        let system =
            instructions.isEmpty ? AgentLoop.toolUseLine : instructions + "\n\n" + AgentLoop.toolUseLine
        var messages = [TraceMessage(role: "system", content: system)]
        var images = 0
        for m in detail.messages {
            if !m.images.isEmpty { images += 1 }
            messages.append(
                TraceMessage(
                    role: m.role.rawValue,
                    content: m.content,
                    toolCalls: m.toolCalls.isEmpty ? nil : m.toolCalls.map(TraceMessage.Call.init),
                    toolCallID: m.toolCallID
                )
            )
        }
        return TraceRecord(
            schema: TraceRecord.schema,
            messages: messages,
            meta: TraceRecord.Meta(
                taskID: task.id,
                parentID: task.parentID,
                agent: task.agentSnapshot?.name,
                model: task.modelID,
                taskType: task.taskType,
                finishedAt: task.finishedAt,
                imagesLeftOut: images
            ),
            labels: labels
        )
    }

    /// Causes linked to each task: hypotheses its mined evidence was linked to, and proposals
    /// that cite it. Per agent, read once.
    static func causes(agentID: UUID, memory: any ImprovementMemoryStore) async throws -> [UUID: [TraceCause]]
    {
        let scope = ImprovementScope.agent(agentID)
        let hypotheses = Dictionary(
            try await memory.memory(scope: scope, limit: 500).map { ($0.hypothesis.id, $0.hypothesis) },
            uniquingKeysWith: { a, _ in a }
        )
        var out: [UUID: [TraceCause]] = [:]
        for e in try await memory.evidence(scope: scope, limit: 5000) {
            guard let id = e.hypothesisID, let h = hypotheses[id] else { continue }
            let cause = TraceCause(text: h.rootCause, status: h.status.rawValue, via: "evidence")
            if !(out[e.taskID] ?? []).contains(cause) { out[e.taskID, default: []].append(cause) }
        }
        for p in try await memory.proposals(agentID: agentID, status: nil) {
            let cause = TraceCause(text: p.cause, status: p.status.rawValue, via: "proposal")
            for task in p.evidence where !(out[task] ?? []).contains(cause) {
                out[task, default: []].append(cause)
            }
        }
        return out
    }

    /// One task's place in the dataset, for the app's Training Example menu: the user's verdict
    /// and why the task is left out (nil when it is in). Nil for a task that isn't finished.
    public struct Status: Hashable, Sendable {
        public var verdict: TraceVerdict?
        public var exclusion: TraceExclusion?
        /// The checks that verified it (empty when left out).
        public var checks: [TraceCheck]

        public init(verdict: TraceVerdict?, exclusion: TraceExclusion?, checks: [TraceCheck]) {
            self.verdict = verdict
            self.exclusion = exclusion
            self.checks = checks
        }
    }

    public static func status(taskID: UUID, stores: EngineStores) async throws -> Status? {
        guard let detail = try await stores.tasks.detail(id: taskID), detail.task.state.isTerminal else {
            return nil
        }
        let verdict = try await stores.memory.traceVerdicts()[taskID]
        let audit = try await SafetyMonitor(stores: stores).audit(taskID: taskID)
        switch assess(detail: detail, audit: audit, verdict: verdict) {
        case .included(let record):
            return Status(verdict: verdict, exclusion: nil, checks: record.labels.checks)
        case .excluded(let reason): return Status(verdict: verdict, exclusion: reason, checks: [])
        }
    }

    /// Looks at every finished task (one agent's when `agentID` is given) and builds the dataset.
    public static func build(stores: EngineStores, agentID: UUID? = nil) async throws -> TraceReport {
        let tasks = try await stores.tasks.tasks(state: nil, agentID: agentID).filter { $0.state.isTerminal }
        let verdicts = try await stores.memory.traceVerdicts()
        let monitor = SafetyMonitor(stores: stores)
        var causesByAgent: [UUID: [UUID: [TraceCause]]] = [:]
        var report = TraceReport(records: [], excluded: [:], tasks: [])
        for task in tasks {
            guard let detail = try await stores.tasks.detail(id: task.id) else { continue }
            if causesByAgent[task.agentID] == nil {
                causesByAgent[task.agentID] = try await causes(agentID: task.agentID, memory: stores.memory)
            }
            let verdict = verdicts[task.id]
            let assessment = assess(
                detail: detail,
                audit: try await monitor.audit(taskID: task.id),
                verdict: verdict,
                causes: causesByAgent[task.agentID]?[task.id] ?? []
            )
            switch assessment {
            case .included(let record):
                report.records.append(record)
                report.tasks.append((task, verdict, nil))
            case .excluded(let reason):
                report.excluded[reason, default: 0] += 1
                report.tasks.append((task, verdict, reason))
            }
        }
        report.records.reverse()
        return report
    }

    /// Writes the records as JSON Lines to a new file readable only by the owner (refuses to
    /// overwrite) and records the export in the audit log (counts only). Returns the line count.
    @discardableResult
    public static func write(_ report: TraceReport, to url: URL, audit: any AuditLog) async throws -> Int {
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw AuditError.exportDestinationExists
        }
        guard
            FileManager.default.createFile(
                atPath: url.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            )
        else { throw CocoaError(.fileWriteUnknown) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        for record in report.records {
            try handle.write(contentsOf: Data((try record.line() + "\n").utf8))
        }
        let left = report.excluded.values.reduce(0, +)
        try await audit.append(
            AuditDraft(
                actor: .user,
                action: .tracesExported,
                detail: try AuditDetail([
                    "records": .int(Int64(report.records.count)), "excluded": .int(Int64(left)),
                ])
            )
        )
        return report.records.count
    }

    /// Records (or clears, with nil) the user's verdict on a finished task, with an audit entry.
    public static func setVerdict(taskID: UUID, _ verdict: TraceVerdict?, stores: EngineStores) async throws {
        guard let task = try await stores.tasks.task(id: taskID) else {
            throw TaskStoreError.invalid("There is no such task.")
        }
        guard task.state.isTerminal else {
            throw TaskStoreError.invalid("Only a finished task can be marked.")
        }
        if verdict == .kept, task.state != .completed {
            throw TaskStoreError.invalid("Only a completed task can be kept as an example.")
        }
        try await stores.memory.setTraceVerdict(taskID: taskID, verdict)
        try await stores.audit.append(
            AuditDraft(
                actor: .user,
                action: .traceVerdict,
                taskID: taskID,
                detail: try AuditDetail(["verdict": .string(verdict?.rawValue ?? "cleared")])
            )
        )
    }
}
