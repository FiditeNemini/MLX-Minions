import Foundation

// RT-011: the task data model. Pure value types: no storage, no execution.

extension TaskState {
    /// Legal lifecycle moves. Terminal states never leave (a finished task is never replayed; a
    /// follow-up is a new task). `waiting` is a pause on a question for the user: answering it
    /// requeues the task, so `waiting` never goes straight back to `running`.
    public func canTransition(to next: TaskState) -> Bool {
        switch self {
        case .queued: [.running, .failed, .cancelled].contains(next)
        case .running: [.waiting, .completed, .failed, .cancelled].contains(next)
        case .waiting: [.queued, .failed, .cancelled].contains(next)
        case .completed, .failed, .cancelled: false
        }
    }
}

/// Hard ceilings for one task; the controller stops the task when any is reached.
public struct TaskBudget: Codable, Hashable, Sendable {
    public var maxSteps: Int
    public var maxTokens: Int
    public var maxWallClockSeconds: Int

    public init(maxSteps: Int = 40, maxTokens: Int = 200_000, maxWallClockSeconds: Int = 1_800) {
        self.maxSteps = maxSteps
        self.maxTokens = maxTokens
        self.maxWallClockSeconds = maxWallClockSeconds
    }

    public var isValid: Bool { maxSteps > 0 && maxTokens > 0 && maxWallClockSeconds > 0 }
}

/// What a task has used so far. Also used as a delta when recording usage.
public struct TaskUsage: Codable, Hashable, Sendable {
    public var steps: Int
    public var toolCalls: Int
    public var tokens: Int
    public var wallClockSeconds: Double

    public init(steps: Int = 0, toolCalls: Int = 0, tokens: Int = 0, wallClockSeconds: Double = 0) {
        self.steps = steps
        self.toolCalls = toolCalls
        self.tokens = tokens
        self.wallClockSeconds = wallClockSeconds
    }

    public static let zero = TaskUsage()

    public var isNonNegative: Bool {
        steps >= 0 && toolCalls >= 0 && tokens >= 0 && wallClockSeconds >= 0 && wallClockSeconds.isFinite
    }

    public func exceeds(_ budget: TaskBudget) -> Bool {
        steps >= budget.maxSteps || tokens >= budget.maxTokens
            || wallClockSeconds >= Double(budget.maxWallClockSeconds)
    }
}

/// Input for creating a task. The task starts `queued`.
public struct NewTask: Sendable {
    public var id: UUID
    public var agentID: UUID
    public var request: String
    public var grants: Set<Capability>
    public var budget: TaskBudget
    public var parentID: UUID?
    /// The host folder the task's workspace tools may read, chosen by the user (an absolute path).
    public var workspace: URL?
    /// RT-013: the finished task this one continues (a follow-up). The new task takes a fresh
    /// copy of the agent as it is now (D-021); the earlier task is never changed or re-run.
    public var continuesTaskID: UUID?
    /// RT-013: earlier conversation the task starts from, stored as its first messages, before
    /// `request` (which becomes the last user message). Empty for an ordinary task.
    public var history: [ChatMessage]
    /// The kind of work; picks the model profile.
    public var taskType: TaskType
    /// The project the task is filed under (UAT 26 Nov), or nil. A subtask or follow-up with
    /// none takes its parent's or earlier task's project.
    public var project: String?
    /// rt-006 (D-076): images attached to the request (sanitised by `ImageIntake`).
    public var images: [ChatImage]

    public init(
        id: UUID = UUID(),
        agentID: UUID,
        request: String,
        grants: Set<Capability> = [],
        budget: TaskBudget = TaskBudget(),
        parentID: UUID? = nil,
        workspace: URL? = nil,
        continuesTaskID: UUID? = nil,
        history: [ChatMessage] = [],
        taskType: TaskType = .general,
        project: String? = nil,
        images: [ChatImage] = []
    ) {
        self.images = images
        self.project = project
        self.taskType = taskType
        self.id = id
        self.agentID = agentID
        self.request = request
        self.grants = grants
        self.budget = budget
        self.parentID = parentID
        self.workspace = workspace
        self.continuesTaskID = continuesTaskID
        self.history = history
    }
}

/// A task as stored.
public struct TaskRecord: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var agentID: UUID
    /// What the user asked for.
    public var request: String
    public var state: TaskState
    /// Capabilities granted to this task alone; the controller enforces them.
    public var grants: Set<Capability>
    public var budget: TaskBudget
    public var usage: TaskUsage
    /// The task that delegated this one (nil: started by the user).
    public var parentID: UUID?
    public var createdAt: Date
    public var updatedAt: Date
    public var startedAt: Date?
    public var finishedAt: Date?
    public var failureReason: String?
    public var finalAnswer: String?
    /// The host folder the task's workspace tools may read (nil: none was chosen).
    public var workspace: URL?
    /// The agent's profile as it was when the task was submitted (D-018). The task runs from this
    /// copy, so editing the agent later changes neither what the task does nor what it shows.
    public var agentSnapshot: AgentProfile?
    /// RT-013: the task this one continues (nil: not a follow-up, or that task was deleted).
    public var continuesTaskID: UUID?
    /// The kind of work; picks the model profile.
    public var taskType: TaskType
    /// RT-007: the model the task runs on, recorded when it first runs (nil: not run yet).
    public var modelID: String?
    /// The model profile version recorded with the model (nil: the app's defaults).
    public var modelProfile: ModelProfile?
    /// The project the task is filed under (UAT 26 Nov), or nil.
    public var project: String?

    public init(
        id: UUID,
        agentID: UUID,
        request: String,
        state: TaskState = .queued,
        grants: Set<Capability> = [],
        budget: TaskBudget = TaskBudget(),
        usage: TaskUsage = .zero,
        parentID: UUID? = nil,
        createdAt: Date,
        updatedAt: Date,
        startedAt: Date? = nil,
        finishedAt: Date? = nil,
        failureReason: String? = nil,
        finalAnswer: String? = nil,
        workspace: URL? = nil,
        agentSnapshot: AgentProfile? = nil,
        continuesTaskID: UUID? = nil,
        taskType: TaskType = .general,
        modelID: String? = nil,
        modelProfile: ModelProfile? = nil,
        project: String? = nil
    ) {
        self.project = project
        self.taskType = taskType
        self.modelID = modelID
        self.modelProfile = modelProfile
        self.id = id
        self.agentID = agentID
        self.request = request
        self.state = state
        self.grants = grants
        self.budget = budget
        self.usage = usage
        self.parentID = parentID
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.failureReason = failureReason
        self.finalAnswer = finalAnswer
        self.workspace = workspace
        self.agentSnapshot = agentSnapshot
        self.continuesTaskID = continuesTaskID
    }
}

/// What a step recorded.
public enum TaskStepKind: String, Codable, CaseIterable, Sendable {
    case modelTurn
    case toolCall
    case toolResult
    /// The agent stopped to ask the user something (the task goes `waiting`).
    case question
    /// The user's reply to a question.
    case answer
    /// Reasoning kept for the log (shown folded).
    case note
    /// A notice for the thread from MLX-Minions or the user (shown as a line): an artifact
    /// staged for review, a tool call that could not be read.
    case event
}

public struct NewTaskStep: Sendable {
    public var kind: TaskStepKind
    public var content: String
    public var toolName: String?
    public var toolCallID: String?

    public init(kind: TaskStepKind, content: String, toolName: String? = nil, toolCallID: String? = nil) {
        self.kind = kind
        self.content = content
        self.toolName = toolName
        self.toolCallID = toolCallID
    }
}

/// One ordered step of a task. `sequence` counts from 1 per task.
public struct TaskStep: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var taskID: UUID
    public var sequence: Int
    public var kind: TaskStepKind
    public var content: String
    public var toolName: String?
    public var toolCallID: String?
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        taskID: UUID,
        sequence: Int,
        kind: TaskStepKind,
        content: String,
        toolName: String? = nil,
        toolCallID: String? = nil,
        createdAt: Date
    ) {
        self.id = id
        self.taskID = taskID
        self.sequence = sequence
        self.kind = kind
        self.content = content
        self.toolName = toolName
        self.toolCallID = toolCallID
        self.createdAt = createdAt
    }
}

/// One message of the task's conversation (system excluded).
public struct TaskMessage: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var taskID: UUID
    public var sequence: Int
    public var role: ChatMessage.Role
    public var content: String
    public var toolCallID: String?
    /// On assistant messages: the tool calls made in that turn.
    public var toolCalls: [ToolCall]
    /// rt-006 (D-076): images on a user message (sanitised files).
    public var images: [ChatImage]
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        taskID: UUID,
        sequence: Int,
        role: ChatMessage.Role,
        content: String,
        toolCallID: String? = nil,
        toolCalls: [ToolCall] = [],
        images: [ChatImage] = [],
        createdAt: Date
    ) {
        self.images = images
        self.id = id
        self.taskID = taskID
        self.sequence = sequence
        self.role = role
        self.content = content
        self.toolCallID = toolCallID
        self.toolCalls = toolCalls
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, taskID, sequence, role, content, toolCallID, toolCalls, images, createdAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        taskID = try c.decode(UUID.self, forKey: .taskID)
        sequence = try c.decode(Int.self, forKey: .sequence)
        role = try c.decode(ChatMessage.Role.self, forKey: .role)
        content = try c.decode(String.self, forKey: .content)
        toolCallID = try c.decodeIfPresent(String.self, forKey: .toolCallID)
        toolCalls = try c.decodeIfPresent([ToolCall].self, forKey: .toolCalls) ?? []
        images = try c.decodeIfPresent([ChatImage].self, forKey: .images) ?? []
        createdAt = try c.decode(Date.self, forKey: .createdAt)
    }

    /// The message as the model sees it.
    public var chatMessage: ChatMessage {
        ChatMessage(
            role: role,
            content: content,
            toolCallID: toolCallID,
            toolCalls: toolCalls,
            images: images
        )
    }
}

/// A task with its steps and messages, each in order.
public struct TaskDetail: Codable, Hashable, Sendable {
    public var task: TaskRecord
    public var steps: [TaskStep]
    public var messages: [TaskMessage]

    public init(task: TaskRecord, steps: [TaskStep], messages: [TaskMessage]) {
        self.task = task
        self.steps = steps
        self.messages = messages
    }
}

/// Size limits applied at the store boundary (the model's output is untrusted input).
public enum TaskLimits {
    public static let maxRequestBytes = 200_000
    public static let maxContentBytes = 1_000_000
    public static let maxReasonBytes = 10_000
    public static let maxNameBytes = 200
    public static let maxInstructionsBytes = 200_000
    public static let maxWorkspacePathBytes = 4_096
    /// Tool calls kept on one assistant message, and the size of their JSON.
    public static let maxToolCallsPerMessage = 64
    public static let maxToolCallsBytes = 1_000_000
    /// rt-006: images on one message.
    public static let maxImagesPerMessage = 8
    public static let maxToolCallIDBytes = 64
    /// A follow-up message (RT-013), after trimming. Minions' limit.
    public static let maxFollowUpBytes = 32_768
    /// Messages carried into one task from the conversation it continues.
    public static let maxHistoryMessages = 1_000
}

/// A task's project name (UAT 26 Nov): a short label the user files tasks under. Validated at
/// the boundary: trimmed, one line, at most `maxLength` characters; blank means none.
public enum TaskProject {
    public static let maxLength = 60

    public static func normalize(_ name: String?) throws(TaskProjectError) -> String? {
        guard let name else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.count <= maxLength else {
            throw TaskProjectError("A project name can be at most \(maxLength) characters.")
        }
        guard !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { throw TaskProjectError("A project name is one line of text.") }
        return trimmed
    }
}

public struct TaskProjectError: LocalizedError, Equatable, Sendable {
    public let errorDescription: String?
    public init(_ text: String) { errorDescription = text }
}
