import Foundation
import MinionsCore
import MinionsEngine

/// SE-004 (D-102, D-103): how a finished task's place in the training data reads in the task
/// thread's Training Example menu.
public enum TrainingExampleText {
    /// The menu's label.
    public static func title(_ status: TraceDataset.Status) -> String {
        if status.exclusion == nil { return "Training Example" }
        if status.verdict == .rejected { return "Not for Training" }
        return "Not a Training Example"
    }

    public static func symbol(_ status: TraceDataset.Status) -> String {
        if status.exclusion == nil { return "checkmark.seal.fill" }
        if status.verdict == .rejected { return "xmark.seal" }
        return "seal"
    }

    /// One sentence on why, for the menu's help and its first line.
    public static func reason(_ status: TraceDataset.Status) -> String {
        guard let exclusion = status.exclusion else {
            let why = status.checks.map {
                switch $0 {
                case .changesApplied: "you applied its changes"
                case .userKept: "you kept it"
                }
            }
            return "In the training data: \(why.joined(separator: " and "))."
        }
        switch exclusion {
        case .notCompleted: return "Only completed tasks can be training examples."
        case .unverified: return "Not in the training data yet: keep it, or apply its changes, to add it."
        case .userRejected: return "You chose not to use it for training."
        case .highRiskFlag: return "Left out: it has a serious risk flag (see the Safety Monitor)."
        case .benchmarkPrompt: return "Left out: its request is a benchmark task, which is never trained on."
        case .noTurns: return "Left out: the model never replied."
        }
    }

    /// Whether Keep can be chosen: a completed task not already kept.
    public static func canKeep(_ status: TraceDataset.Status, state: TaskState) -> Bool {
        state == .completed && status.verdict != .kept
    }
}
