import Foundation
import MinionsCore
import MinionsEngine

/// SE-004 (D-102, D-103): the Training Example menu in a task's thread. The verdict is the
/// user's (audited by `TraceDataset.setVerdict`); whether the task is in the dataset is decided
/// by the same rules as `minions traces export`.
extension AppModel {
    /// Nil for a task that isn't finished, or when it can't be read.
    func trainingStatus(_ taskID: UUID) async -> TraceDataset.Status? {
        try? await TraceDataset.status(taskID: taskID, stores: engine.stores)
    }

    /// Keeps or rejects the task as a training example, or clears the choice (nil). Returns nil
    /// when done, else why not.
    @discardableResult
    func setTrainingVerdict(_ taskID: UUID, _ verdict: TraceVerdict?) async -> String? {
        do {
            try await TraceDataset.setVerdict(taskID: taskID, verdict, stores: engine.stores)
            revisions[taskID, default: 0] += 1
            return nil
        } catch {
            return AppModel.message(error)
        }
    }
}
