import Foundation
import MinionsCore
import MinionsEngine

/// What the task thread says about a task's state (fresh-install report, 3 Dec): one source for
/// the footer, the model label and the failure line, so they can't contradict each other.
public enum TaskStatusText {
    /// BUG-10a, BUG-01: the footer of a task that is not finished and not asking anything. It used
    /// to say "Working…" for a queued task, even while every agent was paused.
    public static func footer(state: TaskState, paused: Bool) -> String {
        switch state {
        case .queued:
            paused
                ? "Waiting: all agents are paused. It starts when you resume them."
                : "Queued: it starts when a slot is free."
        case .running: paused ? "Held: all agents are paused. Its tool calls wait for Resume." : "Working…"
        case .waiting: "Waiting for a subtask…"
        case .completed, .failed, .cancelled: ""
        }
    }

    /// BUG-04: the model label. A task gets its model when it starts, so a queued one names the
    /// default it will most likely use instead of "model not chosen yet".
    public static func model(recorded: String?, state: TaskState, agentModel: String?, defaultModel: String?)
        -> String
    {
        if let recorded { return recorded }
        if let agentModel { return "\(agentModel) (when it starts)" }
        if state == .queued || state == .running {
            return defaultModel.map { "\($0) (default, when it starts)" } ?? "no model installed"
        }
        return "no model"
    }

    /// Track A: a failed task's cause as a fixed line; nil for any other state.
    public static func failure(state: TaskState, reason: String?) -> String? {
        guard state == .failed else { return nil }
        return FailureCode.classify(reason).summary
    }
}
