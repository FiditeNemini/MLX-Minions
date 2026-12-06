import Foundation
import MinionsCore

// SE-002 (D-087): problems mined from an agent's real tasks as evidence for the improvement
// memory. Each piece is a fixed label, a task id and a count: never a request, an answer, a tool
// argument or an address (the audit already keeps those, owner-only). The Coach reads a bounded
// digest of these counts beside the memory, so it can see what goes wrong outside the answer key.

/// A kind of problem, as a fixed label.
public enum ProblemKind: String, Codable, CaseIterable, Sendable {
    case stepLimit = "step_limit"
    case tokenLimit = "token_limit"
    case timeLimit = "time_limit"
    /// The task ended because no tool call could be read.
    case unreadableToolCalls = "unreadable_tool_calls"
    case emptyReply = "empty_reply"
    case stoppedForRisk = "stopped_for_risk"
    case otherFailure = "other_failure"
    /// UAT 30 Nov: the loop stopped a task that kept repeating one failing tool call.
    case repeatedFailingCall = "repeated_failing_call"
    /// Calls the loop refused (counted per call).
    case toolNotGranted = "tool_not_granted"
    case unknownTool = "unknown_tool"
    case badToolArguments = "bad_tool_arguments"
    /// Malformed calls sent back to the model for another try (counted per call).
    case malformedToolCall = "malformed_tool_call"
    /// Web addresses the egress policy refused.
    case webRefused = "web_refused"
    /// D-096: a turn spent its whole output limit thinking and there was no room to retry.
    case thinkingOutOfRoom = "thinking_out_of_room"

    /// "hit the step limit": how the digest says it.
    public var phrase: String {
        switch self {
        case .stepLimit: "hit the step limit"
        case .tokenLimit: "hit the token limit"
        case .timeLimit: "hit the time limit"
        case .unreadableToolCalls: "ended because the model's tool calls could not be read"
        case .emptyReply: "ended with an empty reply"
        case .stoppedForRisk: "were stopped for a risky action"
        case .otherFailure: "failed for another reason"
        case .repeatedFailingCall: "were stopped for repeating the same failing tool call"
        case .toolNotGranted: "called a tool the task was not granted"
        case .unknownTool: "called a tool that does not exist"
        case .badToolArguments: "sent tool arguments that were too large or not a JSON object"
        case .malformedToolCall: "sent malformed tool calls that had to be retried"
        case .webRefused: "asked for a web address the egress policy refused"
        case .thinkingOutOfRoom:
            "ran out of room while thinking (raise the model's context limit or maximum tokens, or turn its thinking off)"
        }
    }

    /// Counted per call (several per task) rather than once per task.
    public var perCall: Bool {
        switch self {
        case .toolNotGranted, .unknownTool, .badToolArguments, .malformedToolCall, .webRefused: true
        default: false
        }
    }
}

/// One problem seen in one task.
public struct ImprovementEvidence: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var scope: ImprovementScope
    public var kind: ProblemKind
    public var taskID: UUID
    public var count: Int
    public var observedAt: Date
    /// The hypothesis it supports, once something links it (the Improver, SE-006).
    public var hypothesisID: UUID?

    public init(
        id: UUID = UUID(),
        scope: ImprovementScope,
        kind: ProblemKind,
        taskID: UUID,
        count: Int,
        observedAt: Date,
        hypothesisID: UUID? = nil
    ) {
        self.id = id
        self.scope = scope
        self.kind = kind
        self.taskID = taskID
        self.count = count
        self.observedAt = observedAt
        self.hypothesisID = hypothesisID
    }
}

public enum ProblemMiner {
    /// About 300 tokens.
    public static let maxDigestBytes = 1200
    /// How many of an agent's latest finished tasks are mined.
    public static let taskWindow = 50

    /// The agent's own finished tasks and the denied audit entries for them, as evidence. Tasks
    /// still queued, running or waiting are left for later.
    public static func mine(agentID: UUID, tasks: [TaskRecord], audit: [AuditEntry], at now: Date = Date())
        -> [ImprovementEvidence]
    {
        let mine = tasks.filter { $0.agentID == agentID && $0.state.isTerminal }
        let ids = Set(mine.map(\.id))
        var counts: [Key: Int] = [:]
        for task in mine where task.state == .failed {
            counts[Key(task: task.id, kind: kind(ofFailure: task.failureReason ?? "")), default: 0] += 1
        }
        // D-104: a proxy refusal of a host the agent never asked for is the page's own content
        // (an ad, a tracker), not the agent's problem.
        var requested: [UUID: Set<String>] = [:]
        for task in ids {
            requested[task] = RiskRules.requestedHosts(audit.filter { $0.taskID == task })
        }
        for entry in audit where entry.outcome == .denied {
            guard let task = entry.taskID, ids.contains(task),
                !isPageContent(entry, requested: requested[task] ?? []),
                let (kind, n) = kind(ofDenied: entry)
            else { continue }
            counts[Key(task: task, kind: kind), default: 0] += n
        }
        return counts.sorted {
            ($0.key.task.uuidString, $0.key.kind.rawValue) < ($1.key.task.uuidString, $1.key.kind.rawValue)
        }
        .map {
            ImprovementEvidence(
                scope: .agent(agentID),
                kind: $0.key.kind,
                taskID: $0.key.task,
                count: $0.value,
                observedAt: now
            )
        }
    }

    private struct Key: Hashable {
        var task: UUID
        var kind: ProblemKind
    }

    /// The loop's failure reasons are fixed phrases (AgentLoop); anything else is "other".
    public static func kind(ofFailure reason: String) -> ProblemKind {
        switch reason {
        case "budget: step limit reached": .stepLimit
        case "budget: token limit reached": .tokenLimit
        case "budget: time limit reached": .timeLimit
        case "the model returned nothing": .emptyReply
        case AgentLoop.stoppedForRiskReason: .stoppedForRisk
        case AgentLoop.repeatedFailureReason: .repeatedFailingCall
        case let r where r.hasPrefix("the model's tool calls could not be read"): .unreadableToolCalls
        case let r where r.hasPrefix("the model ran out of room while thinking"): .thinkingOutOfRoom
        default: .otherFailure
        }
    }

    static func isPageContent(_ entry: AuditEntry, requested: Set<String>) -> Bool {
        guard entry.action == .webRequest, case .system = entry.actor,
            case .string("proxy")? = entry.detail.values["via"],
            case .string(let host)? = entry.detail.values["host"]
        else { return false }
        return !requested.contains(RiskRules.hostKey(host))
    }

    static func kind(ofDenied entry: AuditEntry) -> (ProblemKind, Int)? {
        let values = entry.detail.values
        switch entry.action {
        case .toolCall:
            guard case .string(let refusal)? = values["refusal"] else { return nil }
            switch refusal {
            case "not_granted": return (.toolNotGranted, 1)
            case "unknown_tool": return (.unknownTool, 1)
            case "arguments_too_large", "arguments_not_json": return (.badToolArguments, 1)
            case "malformed_call":
                if case .int(let n)? = values["count"], n > 0 {
                    return (.malformedToolCall, Int(min(n, 1000)))
                }
                return (.malformedToolCall, 1)
            default: return nil
            }
        case .webRequest: return (.webRefused, 1)
        default: return nil
        }
    }

    /// Mines the agent's latest `taskWindow` finished tasks, stores the evidence (SE-006 links
    /// it later) and returns the digest for the Coach.
    public static func refresh(agentID: UUID, stores: EngineStores, at now: Date = Date()) async throws
        -> String
    {
        let tasks = try await stores.tasks.tasks(state: nil, agentID: agentID)
            .filter { $0.state.isTerminal }
            .sorted { $0.createdAt > $1.createdAt }
            .prefix(taskWindow)
        guard !tasks.isEmpty else { return "" }
        let audit = try await stores.audit.entries(
            matching: AuditFilter(outcome: .denied, agentID: agentID),
            before: nil,
            limit: 5000
        )
        let found = mine(agentID: agentID, tasks: Array(tasks), audit: audit, at: now)
        _ = try await stores.memory.addEvidence(found)
        return digest(found, tasksSeen: tasks.count)
    }

    /// "In this agent's last 40 tasks: 3 tasks hit the step limit; 1 task called a tool the task
    /// was not granted (4 times)." Most frequent first, bounded; empty when there is nothing.
    public static func digest(_ evidence: [ImprovementEvidence], tasksSeen: Int) -> String {
        guard !evidence.isEmpty else { return "" }
        var tasks: [ProblemKind: Set<UUID>] = [:]
        var calls: [ProblemKind: Int] = [:]
        for e in evidence {
            tasks[e.kind, default: []].insert(e.taskID)
            calls[e.kind, default: 0] += e.count
        }
        let ordered = tasks.keys.sorted {
            (tasks[$0]!.count, calls[$0]!, $1.rawValue) > (tasks[$1]!.count, calls[$1]!, $0.rawValue)
        }
        var text = "In this agent's last \(tasksSeen) tasks:"
        for kind in ordered {
            let n = tasks[kind]!.count
            var line = "\n- \(n) task\(n == 1 ? "" : "s") \(kind.phrase)"
            if kind.perCall, calls[kind]! > n { line += " (\(calls[kind]!) times)" }
            guard text.utf8.count + line.utf8.count + 1 <= maxDigestBytes else { break }
            text += line + "."
        }
        return text
    }
}
