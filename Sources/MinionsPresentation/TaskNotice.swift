import Foundation
import MinionsCore

/// p8-notifications (OB-005): the notification a status event deserves, if any. A task that asks
/// you something, and the end of a top-level task (done or failed). Subtasks, progress and
/// cancellations (you did that) stay quiet; so does waiting for the model.
public struct TaskNotice: Equatable, Sendable {
    public var taskID: UUID
    public var title: String
    public var body: String

    public static func make(_ event: StatusEvent, task: TaskRecord, agent: String) -> TaskNotice? {
        guard task.parentID == nil else { return nil }
        let headline = PageNames(agents: [:], tasks: [task.id: task.request]).task(task.id)
        switch event.event {
        case .question:
            return TaskNotice(taskID: task.id, title: "\(agent) needs your answer", body: headline)
        case .finished where task.state == .completed:
            return TaskNotice(taskID: task.id, title: "\(agent) finished", body: headline)
        case .finished where task.state == .failed:
            let why = task.failureReason.map { " — " + String($0.prefix(200)) } ?? ""
            return TaskNotice(taskID: task.id, title: "\(agent)'s task failed", body: headline + why)
        default:
            return nil
        }
    }
}
