import Foundation
import MinionsCore

// RT-011: the store protocols for agents and tasks. The app, CLI and server depend on these only;
// MinionsStore implements them on SQLite, and tests can use any other implementation.

public enum TaskStoreError: Error, Equatable, Sendable, LocalizedError {
    case agentNotFound(UUID)
    case agentHasTasks(UUID)
    case taskNotFound(UUID)
    case parentNotFound(UUID)
    case illegalTransition(taskID: UUID, from: TaskState, to: TaskState)
    case taskIsActive(UUID)
    case invalid(String)
    case tooLarge(String)
    /// A stored row failed validation on read.
    case corrupt(String)

    public var errorDescription: String? {
        switch self {
        case .agentNotFound: "That agent no longer exists."
        case .agentHasTasks: "That agent has tasks; remove them before deleting the agent."
        case .taskNotFound: "That task no longer exists."
        case .parentNotFound: "The parent task no longer exists."
        case .illegalTransition(_, let from, let to): "A \(from.rawValue) task cannot become \(to.rawValue)."
        case .taskIsActive: "A queued, running or waiting task cannot be deleted; cancel it first."
        case .invalid(let message): message
        case .tooLarge(let field): "\(field) is too large."
        case .corrupt(let message): "Stored data is invalid: \(message)"
        }
    }
}

public protocol AgentStore: Sendable {
    /// Agents in creation order.
    func agents() async throws -> [AgentProfile]
    func agent(id: UUID) async throws -> AgentProfile?
    /// Inserts or replaces by id, keeping creation order.
    func saveAgent(_ agent: AgentProfile) async throws
    /// Throws `agentNotFound`, or `agentHasTasks` while tasks still reference it.
    func deleteAgent(id: UUID) async throws

    /// D-080: the teams with a colour or a place, placed ones first by position.
    func teamStyles() async throws -> [TeamStyle]
    /// Nil clears it. The team keeps its place.
    func setTeamColour(_ colour: TeamColour?, for team: String) async throws
    /// The teams in list order; teams not named keep their colour and sort after them.
    func setTeamOrder(_ teams: [String]) async throws
    /// Carries a team's style to its new name; onto an existing team, that team's style wins.
    /// A blank name drops the style.
    func renameTeamStyle(_ team: String, to newName: String) async throws
}

public protocol TaskStore: Sendable {
    /// Creates a task in `queued`, with a copy of its agent's profile as it is now (D-018).
    /// Throws `agentNotFound` / `parentNotFound` / `invalid`.
    func createTask(_ new: NewTask) async throws -> TaskRecord
    func task(id: UUID) async throws -> TaskRecord?
    /// The task with its steps and messages in order; nil when absent.
    func detail(id: UUID) async throws -> TaskDetail?
    /// Newest first. Both filters are optional and combine.
    func tasks(state: TaskState?, agentID: UUID?) async throws -> [TaskRecord]
    /// The tasks delegated by `parentID`, oldest first.
    func children(of parentID: UUID) async throws -> [TaskRecord]
    /// The oldest queued task (FIFO), without changing it.
    func nextQueued() async throws -> TaskRecord?

    /// Moves a task through a legal transition or throws `illegalTransition`. Sets `startedAt` on
    /// the first `running`, `finishedAt` on a terminal state; `failureReason` is kept only for
    /// `failed`, `finalAnswer` only for `completed`.
    func transition(
        taskID: UUID,
        to state: TaskState,
        failureReason: String?,
        finalAnswer: String?
    ) async throws -> TaskRecord

    func appendStep(taskID: UUID, _ step: NewTaskStep) async throws -> TaskStep
    func appendMessage(
        taskID: UUID,
        role: ChatMessage.Role,
        content: String,
        toolCallID: String?,
        toolCalls: [ToolCall],
        images: [ChatImage]
    ) async throws -> TaskMessage
    /// Adds `delta` to the task's counters (never negative).
    func recordUsage(taskID: UUID, delta: TaskUsage) async throws -> TaskRecord
    /// RT-007: the model (and profile) the task runs on, set once at its first run; a task that
    /// already has one keeps it. Returns the task as stored.
    func recordModel(taskID: UUID, _ choice: ModelChoice) async throws -> TaskRecord

    /// Launch-time recovery: tasks a previous process left `running` become `failed` with an
    /// "interrupted" reason. Nothing that ran restarts by itself (no automatic replay); the user
    /// sends a follow-up to continue. `queued` tasks never started, so they stay queued (D-112);
    /// `waiting` tasks hold no live work and still wait for the user. Returns the recovered ids.
    func recoverInterruptedTasks() async throws -> [UUID]

    /// Files a task under a project (UAT 26 Nov), in any state; nil or blank clears it. The name
    /// is validated (`TaskProject.normalize`). Returns the task as stored.
    func setProject(taskID: UUID, _ name: String?) async throws -> TaskRecord

    /// Renames a project on every task filed under it (nil or blank: they are unfiled). Returns
    /// how many tasks changed.
    func renameProject(_ name: String, to newName: String?) async throws -> Int

    /// Deletes a finished task with its steps and messages; its children are kept, unparented.
    func deleteTask(id: UUID) async throws

    /// Safety monitor (D-065): ids of tasks whose request, final answer, failure reason, step text
    /// or tool names contain `text` (case-insensitive, literal), newest first, at most `limit`
    /// (clamped to 1...1000). Blank text matches nothing.
    func searchTasks(containing text: String, limit: Int) async throws -> [UUID]
}

extension TaskStore {
    public func transition(taskID: UUID, to state: TaskState) async throws -> TaskRecord {
        try await transition(taskID: taskID, to: state, failureReason: nil, finalAnswer: nil)
    }

    public func appendMessage(
        taskID: UUID,
        role: ChatMessage.Role,
        content: String,
        toolCallID: String?,
        toolCalls: [ToolCall]
    ) async throws -> TaskMessage {
        try await appendMessage(
            taskID: taskID,
            role: role,
            content: content,
            toolCallID: toolCallID,
            toolCalls: toolCalls,
            images: []
        )
    }

    public func appendMessage(
        taskID: UUID,
        role: ChatMessage.Role,
        content: String,
        toolCallID: String?
    ) async throws -> TaskMessage {
        try await appendMessage(
            taskID: taskID,
            role: role,
            content: content,
            toolCallID: toolCallID,
            toolCalls: []
        )
    }
}

/// The reason recorded on tasks recovered at launch.
public let interruptedTaskReason = "interrupted: Minions closed before this task finished"
