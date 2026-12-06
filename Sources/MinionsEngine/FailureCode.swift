import Foundation

/// Track A (BUG-06, D-111): why a task failed, as a fixed code the audit log can carry. The task's
/// own `failureReason` is free text (it may name an agent, a model or a toolset), so the audit keeps
/// only this code: content-free, like every other audit detail.
public enum FailureCode: String, Sendable, CaseIterable {
    /// Minions closed (or relaunched) before the task finished: launch recovery or quit.
    case interrupted
    case stepLimit = "step_limit"
    case tokenLimit = "token_limit"
    case timeLimit = "time_limit"
    case modelUnavailable = "model_unavailable"
    case agentMissing = "agent_missing"
    case toolsetUnpublished = "toolset_unpublished"
    case skillMissing = "skill_missing"
    case unreadableToolCalls = "unreadable_tool_calls"
    case emptyReply = "empty_reply"
    case repeatedFailingCall = "repeated_failing_call"
    case riskyCalls = "risky_calls"
    case couldNotStart = "could_not_start"
    /// Anything else: an error thrown by the model or a store.
    case error

    /// The code for a task's failure text. The loop's reasons are fixed phrases, so this is exact
    /// for them; anything it does not recognise is `error`.
    public static func classify(_ reason: String?) -> FailureCode {
        guard let reason else { return .error }
        if reason == interruptedTaskReason || reason.hasPrefix("interrupted:") { return .interrupted }
        if reason.hasPrefix("budget: step") { return .stepLimit }
        if reason.hasPrefix("budget: token") { return .tokenLimit }
        if reason.hasPrefix("budget: time") { return .timeLimit }
        if reason.hasPrefix("could not start:") { return .couldNotStart }
        if reason == AgentLoop.repeatedFailureReason { return .repeatedFailingCall }
        if reason == AgentLoop.stoppedForRiskReason { return .riskyCalls }
        if reason == "the agent no longer exists" { return .agentMissing }
        if reason.hasPrefix("the agent's toolset ") { return .toolsetUnpublished }
        if reason.hasPrefix("the agent's skill ") { return .skillMissing }
        if reason.hasPrefix("the model's tool calls could not be read") { return .unreadableToolCalls }
        if reason == "the model returned nothing" { return .emptyReply }
        if reason == ModelChoice.noModelReason || reason.contains("isn't installed. Choose another") {
            return .modelUnavailable
        }
        return .error
    }

    /// A short fixed line for the task header and the feedback report.
    public var summary: String {
        switch self {
        case .interrupted: "Interrupted: Minions closed before it finished"
        case .stepLimit: "Stopped at its step limit"
        case .tokenLimit: "Stopped at its token limit"
        case .timeLimit: "Stopped at its time limit"
        case .modelUnavailable: "Its model isn't available"
        case .agentMissing: "Its agent no longer exists"
        case .toolsetUnpublished: "Its agent's toolset isn't published"
        case .skillMissing: "Its agent's skill no longer exists"
        case .unreadableToolCalls: "The model's tool calls could not be read"
        case .emptyReply: "The model returned nothing"
        case .repeatedFailingCall: "Repeated the same failing tool call"
        case .riskyCalls: "Stopped after repeated risky calls"
        case .couldNotStart: "Could not start"
        case .error: "An error stopped it"
        }
    }
}

/// Track A (BUG-06): what kind of failure a tool call ended in, for the audit log. The text the
/// model reads stays out of the audit; this code goes in.
public enum ToolFailureCode: String, Sendable, CaseIterable {
    case badArguments = "bad_arguments"
    case notFound = "not_found"
    case tooLarge = "too_large"
    case timeout
    case refused
    /// The tool threw (a fault the model did not cause).
    case threw
    case other

    public static func classify(_ text: String) -> ToolFailureCode {
        let t = text.lowercased()
        if t.hasPrefix("the ") && t.contains(" tool failed:") { return .threw }
        if t.contains("timed out") || t.contains("time limit") { return .timeout }
        if t.contains("expected {") || t.contains("must be") || t.hasPrefix("give ")
            || t.contains("unknown argument") || t.contains("missing argument")
            || t.contains("unknown outcome")
            || t.contains("arguments")
        {
            return .badArguments
        }
        if t.contains("limited to") || t.contains("too large") || t.contains("too long") { return .tooLarge }
        if t.contains("no such") || t.contains("there is no") || t.contains("not found")
            || t.contains("doesn't exist") || t.contains("does not exist")
        {
            return .notFound
        }
        if t.contains("refused") || t.contains("not allowed") || t.contains("isn't allowed")
            || t.contains("blocked") || t.contains("can't ")
        {
            return .refused
        }
        return .other
    }
}
