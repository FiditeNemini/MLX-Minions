import Foundation

/// An agent profile: who the agent is and what it may be granted. Stored, not executed.
public struct AgentProfile: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var instructions: String
    /// Capabilities a task for this agent may be granted. A task still needs its own grant.
    public var allowedCapabilities: Set<Capability>
    /// Skills assigned to this agent (ROADMAP BL-004); guidance to the model, not a boundary.
    public var skills: [String]
    /// RT-007: the model this agent's tasks run on (a folder name in the models folder); nil uses
    /// the default model. A missing model fails the task: never a silent switch (ST-009).
    public var model: String?
    /// toolsets (D-043): the published toolset this agent's sandbox tasks run with (its image and
    /// tools). Nil: the plain toolchain sandbox. One that isn't published fails the task (ST-009).
    public var toolset: String?
    /// agent-teams (D-078): the team this agent is grouped under on the Agents page (nil: none).
    /// A label for the user only: it grants nothing and the model never sees it.
    public var team: String?
    /// D-081: the most context this agent's tasks use (nil: the model's limit). The smaller of
    /// this and the model's limit applies; compaction keeps tasks within it.
    public var contextLimit: Int?
    /// D-129: tools switched off for this agent (exact names, toolset tools as `toolset__tool`).
    /// It only narrows what the grants give; tools that need no grant can't be switched off.
    public var disabledTools: Set<String> = []

    public init(
        id: UUID = UUID(),
        name: String,
        instructions: String,
        allowedCapabilities: Set<Capability> = [],
        skills: [String] = [],
        model: String? = nil,
        toolset: String? = nil,
        team: String? = nil,
        contextLimit: Int? = nil
    ) {
        self.contextLimit = contextLimit
        self.toolset = toolset
        self.team = team
        self.id = id
        self.name = name
        self.instructions = instructions
        self.allowedCapabilities = allowedCapabilities
        self.skills = skills
        self.model = model
    }
}

extension AgentProfile {
    enum CodingKeys: String, CodingKey {
        case id, name, instructions, allowedCapabilities, skills, model, toolset, team, contextLimit,
            disabledTools
    }

    /// Profiles saved before a field existed (task snapshots, exports) still decode.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(UUID.self, forKey: .id),
            name: try c.decode(String.self, forKey: .name),
            instructions: try c.decode(String.self, forKey: .instructions),
            allowedCapabilities: try c.decodeIfPresent(Set<Capability>.self, forKey: .allowedCapabilities)
                ?? [],
            skills: try c.decodeIfPresent([String].self, forKey: .skills) ?? [],
            model: try c.decodeIfPresent(String.self, forKey: .model),
            toolset: try c.decodeIfPresent(String.self, forKey: .toolset),
            team: try c.decodeIfPresent(String.self, forKey: .team),
            contextLimit: try c.decodeIfPresent(Int.self, forKey: .contextLimit)
        )
        disabledTools = try c.decodeIfPresent(Set<String>.self, forKey: .disabledTools) ?? []
    }
}

/// D-129: names of tools an agent may have switched off: tool names as the registry spells them.
public enum AgentToolNames {
    public static let maxCount = 200

    public static func validate(_ names: Set<String>) throws(AgentToolNamesError) {
        guard names.count <= maxCount else {
            throw AgentToolNamesError("An agent can have at most \(maxCount) tools switched off.")
        }
        for name in names {
            guard (1...128).contains(name.utf8.count),
                name.unicodeScalars.allSatisfy({
                    CharacterSet.alphanumerics.contains($0) || "_-.".unicodeScalars.contains($0)
                }),
                name.allSatisfy(\.isASCII)
            else { throw AgentToolNamesError("\"\(name)\" isn't a tool name.") }
        }
    }
}

public struct AgentToolNamesError: Error, LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// An agent's context limit (D-081): nil or 0 is the model's limit; otherwise 2048 to 10M tokens.
public enum AgentContextLimit {
    public static let range = 2048...10_000_000

    public static func normalize(_ tokens: Int?) throws(AgentContextLimitError) -> Int? {
        guard let tokens, tokens != 0 else { return nil }
        guard range.contains(tokens) else {
            throw AgentContextLimitError("An agent's context limit is between 2,048 and 10,000,000 tokens.")
        }
        return tokens
    }
}

public struct AgentContextLimitError: Error, LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// An agent's team name (D-078): trimmed, one line, at most `maxLength` characters; blank is none.
public enum AgentTeam {
    public static let maxLength = 60

    public static func normalize(_ name: String?) throws(AgentTeamError) -> String? {
        guard let name else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.count <= maxLength else {
            throw AgentTeamError("A team name can be at most \(maxLength) characters.")
        }
        guard !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { throw AgentTeamError("A team name is one line of text.") }
        return trimmed
    }
}

/// A team's label colour (UAT 28 Nov, D-080): the system's named colours, like Finder tags.
public enum TeamColour: String, Codable, CaseIterable, Sendable {
    case red, orange, yellow, green, mint, teal, blue, indigo, purple, pink, brown, gray

    public var title: String { rawValue == "gray" ? "Grey" : rawValue.capitalized }
}

/// How a team shows in the Agents list: its colour and place (D-080). Teams without one sort
/// after the placed ones, by name. Names match case-insensitively, like the grouping.
public struct TeamStyle: Codable, Equatable, Sendable {
    public var name: String
    public var colour: TeamColour?
    public var position: Int

    public init(name: String, colour: TeamColour?, position: Int) {
        self.name = name
        self.colour = colour
        self.position = position
    }
}

public struct AgentTeamError: LocalizedError, Equatable, Sendable {
    public let errorDescription: String?
    public init(_ text: String) { errorDescription = text }
}

/// Host-side capabilities. The controller enforces these per task; the prompt never does.
public enum Capability: String, Codable, CaseIterable, Sendable {
    /// Read-only workspace tools (list, read, search) over the task's workspace folder.
    case workspaceRead
    /// Run commands in an offline, disposable sandbox (Apple Container).
    case sandbox
    /// Web search and page fetch through the filtering egress proxy.
    case webSearch
    case webFetch
    /// Open `.onion` sites through Tor, behind the onion content guard (D-056). Needs `webFetch`
    /// on the same task and the MLX-Minions exit running Tor.
    case webOnion
    /// Message other agents and attach artifacts.
    case messaging
    /// Hand a sub-task to another agent.
    case delegation
    /// SE-006 (D-089): read the improvement memory and mined problems, and file proposal cards.
    /// Never changes an agent: the user measures and decides.
    case improvement
    /// xcode-acp (D-109): propose changes to the workspace's text files (`propose_write`,
    /// `propose_edit`). Nothing is written: changes are staged in the task's workspace copy and
    /// reach the folder only when the user approves each file (reviewed apply, or an editor's
    /// per-file permission over ACP).
    case proposeEdits
}

/// Task lifecycle, mirroring Minions' states so status events and history stay comparable.
public enum TaskState: String, Codable, CaseIterable, Sendable {
    case queued, running, waiting, completed, failed, cancelled

    public var isTerminal: Bool { self == .completed || self == .failed || self == .cancelled }
}

/// What happened to a task, as a fixed vocabulary. Replaces Minions' free-text `summary`: the
/// label is derived from the case, never from task content.
public enum StatusEventKind: String, Codable, CaseIterable, Sendable {
    case queued, started, tool, toolResult, waiting, resumed, finished, interrupted
    case artifactStaged, applied, followUp, question, answered
}

/// Why a task is waiting. Enumerated, never free text (OB-001).
public enum WaitReason: String, Codable, CaseIterable, Sendable {
    /// Queued behind the single in-process model slot (`SingleFlight.waiting`).
    case modelSlot
    /// Needs the user: a question or a review.
    case user
}

/// The content-free status envelope (Minions envelope v2): ids, enumerated states and reasons,
/// counts and timestamps only — never prompts, outputs, file names, URLs or free text. Structurally
/// there is no `String` payload field, so content cannot be added by accident (OB-001). This is
/// what the observer and recordings see.
public struct StatusEvent: Codable, Hashable, Sendable {
    public static let envelopeVersion = 2
    /// The envelope's constant `kind` discriminator.
    public static let envelopeKind = "task-status"

    public var version: Int
    /// Assigned by the outbox on enqueue (monotonic, gapless); 0 until then.
    public var sequence: UInt64
    public var taskID: UUID
    public var agentID: UUID
    public var parentID: UUID?
    public var event: StatusEventKind
    public var state: TaskState
    /// Why the task is held up: `.user` while `state == .waiting`, `.modelSlot` on a `waiting`
    /// event of a running task queued behind the model. Older envelopes omit it.
    public var reason: WaitReason?
    public var timestamp: Date
    public var toolCalls: Int
    public var tokens: Int

    /// Stable delivery id, `status-<task>-<sequence>`, as in Minions.
    public var id: String { "status-\(taskID.uuidString.lowercased())-\(sequence)" }

    public init(
        sequence: UInt64 = 0,
        taskID: UUID,
        agentID: UUID,
        parentID: UUID? = nil,
        event: StatusEventKind? = nil,
        state: TaskState,
        reason: WaitReason? = nil,
        timestamp: Date,
        toolCalls: Int = 0,
        tokens: Int = 0
    ) {
        self.version = Self.envelopeVersion
        self.sequence = sequence
        self.taskID = taskID
        self.agentID = agentID
        self.parentID = parentID
        self.event = event ?? Self.defaultEvent(for: state)
        self.state = state
        self.reason = reason
        self.timestamp = timestamp
        self.toolCalls = toolCalls
        self.tokens = tokens
    }

    private static func defaultEvent(for state: TaskState) -> StatusEventKind {
        switch state {
        case .queued: .queued
        case .running: .started
        case .waiting: .waiting
        case .completed, .failed, .cancelled: .finished
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, version, kind, sequence, event, status, reason, timestamp, toolCalls, tokens
        case taskID = "taskId"
        case agentID = "agentId"
        case parentID = "parentId"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        sequence = try c.decode(UInt64.self, forKey: .sequence)
        taskID = try c.decode(UUID.self, forKey: .taskID)
        agentID = try c.decode(UUID.self, forKey: .agentID)
        parentID = try c.decodeIfPresent(UUID.self, forKey: .parentID)
        state = try c.decode(TaskState.self, forKey: .status)
        event = try c.decodeIfPresent(StatusEventKind.self, forKey: .event) ?? Self.defaultEvent(for: state)
        reason = try c.decodeIfPresent(WaitReason.self, forKey: .reason)
        timestamp = try c.decode(Date.self, forKey: .timestamp)
        toolCalls = try c.decodeIfPresent(Int.self, forKey: .toolCalls) ?? 0
        tokens = try c.decodeIfPresent(Int.self, forKey: .tokens) ?? 0
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(version, forKey: .version)
        try c.encode(Self.envelopeKind, forKey: .kind)
        try c.encode(taskID, forKey: .taskID)
        try c.encode(agentID, forKey: .agentID)
        try c.encodeIfPresent(parentID, forKey: .parentID)
        try c.encode(sequence, forKey: .sequence)
        try c.encode(event, forKey: .event)
        try c.encode(state, forKey: .status)
        try c.encodeIfPresent(reason, forKey: .reason)
        try c.encode(timestamp, forKey: .timestamp)
        try c.encode(toolCalls, forKey: .toolCalls)
        try c.encode(tokens, forKey: .tokens)
    }
}
