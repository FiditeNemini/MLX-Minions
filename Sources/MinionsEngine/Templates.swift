import Foundation
import MinionsCore

/// A saved task to start again (RT-019): it fills the composer; nothing starts by itself, and the
/// composer's rules (the agent's allowance, the web switch) decide the grants each time.
public struct TaskTemplate: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var agentID: UUID
    public var request: String
    public var grants: Set<Capability>
    public var taskType: TaskType
    /// The workspace folder's path, if the task had one (it may have moved since).
    public var workspacePath: String?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        agentID: UUID,
        request: String,
        grants: Set<Capability>,
        taskType: TaskType,
        workspacePath: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.agentID = agentID
        self.request = request
        self.grants = grants
        self.taskType = taskType
        self.workspacePath = workspacePath
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// From a task: its request, agent, grants, kind of work and folder; named by its first line.
    public static func from(_ task: TaskRecord) -> TaskTemplate {
        let first = task.request.split(whereSeparator: \.isNewline).first.map(String.init) ?? "Task"
        return TaskTemplate(
            name: String(first.trimmingCharacters(in: .whitespaces).prefix(60)),
            agentID: task.agentID,
            request: task.request,
            grants: task.grants,
            taskType: task.taskType,
            workspacePath: task.workspace?.path
        )
    }

    public var problems: [String] {
        var out: [String] = []
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { out.append("Give the template a name.") }
        if name.utf8.count > TaskLimits.maxNameBytes { out.append("The name is too long.") }
        let request = request.trimmingCharacters(in: .whitespacesAndNewlines)
        if request.isEmpty { out.append("Say what the task is.") }
        if request.utf8.count > TaskLimits.maxRequestBytes { out.append("The request is too long.") }
        return out
    }
}

public protocol TemplateStore: Sendable {
    /// By name.
    func templates() async throws -> [TaskTemplate]
    /// Inserts or replaces (validated).
    func save(_ template: TaskTemplate) async throws
    func delete(id: UUID) async throws
}
