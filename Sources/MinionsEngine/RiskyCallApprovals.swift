import Foundation
import Synchronization

// D-070 (user, 25 Nov): what happens when an agent makes a risky tool call (`RiskRules`), chosen
// by the owner like Claude Code's permission modes. The controller decides, never the prompt:
// a call waiting for approval simply doesn't run until the owner answers.

public enum RiskyCallMode: String, Codable, CaseIterable, Sendable {
    /// Every risky call waits for the owner: Allow or Deny.
    case ask
    /// As `ask`, plus Always Allow, which remembers what was approved for that agent; calls whose
    /// every risky part is remembered run without asking.
    case allowList
    /// Risky calls run; the Safety Monitor still flags them.
    case yolo
    /// No one is asked: the third risky call in a run stops the task (D-069; the CLI's mode).
    case stop

    public var title: String {
        switch self {
        case .ask: "Ask every time"
        case .allowList: "Ask, and remember what I allow"
        case .yolo: "Allow all (YOLO)"
        case .stop: "Stop after 3 (don't ask)"
        }
    }

    public var detail: String {
        switch self {
        case .ask: "Each risky command waits until you allow or deny it."
        case .allowList:
            "Each new kind of risky command waits for you; Always Allow remembers it for that agent."
        case .yolo: "Risky commands run. They're still flagged in the Safety Monitor."
        case .stop: "Nobody is asked. A task is stopped at its third risky command."
        }
    }
}

/// A remembered approval: this agent may make calls whose risky part is exactly this.
public struct RiskyCallRule: Codable, Hashable, Sendable, Identifiable {
    public var agentID: UUID
    public var agentName: String
    public var reason: String
    public var token: String
    public var createdAt: Date

    public init(agentID: UUID, agentName: String, match: RiskMatch, createdAt: Date = Date()) {
        self.agentID = agentID
        self.agentName = String(agentName.prefix(80))
        reason = match.reason
        token = match.token
        self.createdAt = createdAt
    }

    public var id: String { "\(agentID.uuidString)|\(reason)|\(token)" }

    public func covers(_ match: RiskMatch, agent: UUID) -> Bool {
        agent == agentID && match.reason == reason && match.token == token
    }
}

/// A risky call waiting for the owner.
public struct RiskyCallRequest: Sendable, Identifiable, Equatable {
    public var id: UUID
    public var taskID: UUID
    public var agentID: UUID
    public var agentName: String
    public var toolName: String
    /// The call's arguments as the model sent them (untrusted text: show, never run).
    public var argumentsJSON: String
    public var matches: [RiskMatch]
    /// The parts not already remembered: what Always Allow would add.
    public var unapproved: [RiskMatch]
    public var at: Date
}

public enum RiskyCallDecision: String, Sendable {
    case allowOnce, allowAlways, deny
}

/// The owner's choice of mode, the remembered rules, and the calls waiting now. One per process,
/// shared by the agent loop (which waits here) and the app (which shows and answers requests).
public final class RiskyCallApprovals: Sendable {
    private struct State {
        var mode: RiskyCallMode
        var rules: [RiskyCallRule] = []
        var pending:
            [UUID: (request: RiskyCallRequest, wake: CheckedContinuation<RiskyCallDecision, Never>)] = [:]
        var onChange: (@Sendable () -> Void)?
    }

    private let state: Mutex<State>

    public init(mode: RiskyCallMode = .stop, rules: [RiskyCallRule] = []) {
        state = Mutex(State(mode: mode, rules: rules))
    }

    public var mode: RiskyCallMode { state.withLock { $0.mode } }
    public var rules: [RiskyCallRule] { state.withLock { $0.rules } }
    public var pending: [RiskyCallRequest] {
        state.withLock { $0.pending.values.map(\.request).sorted { $0.at < $1.at } }
    }

    /// Called (on any thread) whenever the mode, the rules or the pending requests change.
    public func onChange(_ action: (@Sendable () -> Void)?) { state.withLock { $0.onChange = action } }

    public func setMode(_ mode: RiskyCallMode) {
        let released = state.withLock { state -> [CheckedContinuation<RiskyCallDecision, Never>] in
            state.mode = mode
            // Nobody to ask any more: what was waiting runs (YOLO) or is refused (stop).
            guard mode == .yolo || mode == .stop else { return [] }
            defer { state.pending = [:] }
            return state.pending.values.map(\.wake)
        }
        for wake in released { wake.resume(returning: mode == .yolo ? .allowOnce : .deny) }
        changed()
    }

    public func setRules(_ rules: [RiskyCallRule]) {
        state.withLock { $0.rules = rules }
        changed()
    }

    public func removeRule(id: String) {
        state.withLock { $0.rules.removeAll { $0.id == id } }
        changed()
    }

    /// The parts of `matches` this agent isn't already allowed (in `allowList` mode).
    public func unapproved(_ matches: [RiskMatch], agent: UUID) -> [RiskMatch] {
        let rules = rules
        return matches.filter { match in !rules.contains { $0.covers(match, agent: agent) } }
    }

    /// Waits for the owner's answer. Cancelling the waiting task withdraws the request (and the
    /// task ends as cancelled, so the answer no longer matters).
    public func request(_ request: RiskyCallRequest) async throws -> RiskyCallDecision {
        let id = request.id
        let decision = await withTaskCancellationHandler {
            await withCheckedContinuation { (wake: CheckedContinuation<RiskyCallDecision, Never>) in
                let registered = state.withLock { state -> Bool in
                    guard !Task.isCancelled else { return false }
                    state.pending[id] = (request, wake)
                    return true
                }
                if registered { changed() } else { wake.resume(returning: .deny) }
            }
        } onCancel: {
            let wake = state.withLock { $0.pending.removeValue(forKey: id)?.wake }
            wake?.resume(returning: .deny)
            changed()
        }
        try Task.checkCancellation()
        return decision
    }

    /// The owner's answer. Always Allow remembers each unapproved part for the request's agent.
    /// Returns false when the request is no longer waiting.
    @discardableResult
    public func resolve(_ id: UUID, _ decision: RiskyCallDecision) -> Bool {
        let wake = state.withLock { state -> CheckedContinuation<RiskyCallDecision, Never>? in
            guard let entry = state.pending.removeValue(forKey: id) else { return nil }
            if decision == .allowAlways {
                for match in entry.request.unapproved
                where !state.rules.contains(where: { $0.covers(match, agent: entry.request.agentID) }) {
                    state.rules.append(
                        RiskyCallRule(
                            agentID: entry.request.agentID,
                            agentName: entry.request.agentName,
                            match: match
                        )
                    )
                }
            }
            return entry.wake
        }
        guard let wake else { return false }
        wake.resume(returning: decision)
        changed()
        return true
    }

    private func changed() { state.withLock { $0.onChange }?() }
}
