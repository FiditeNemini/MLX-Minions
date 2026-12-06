import Foundation
import MinionsCore

// RT-012..015: the contract between the agent loop and its tools. A tool is a schema (`ToolSpec`)
// plus a handler; the registry decides which tools a task sees and may run from the task's grants.
// The model's arguments are untrusted input: every handler decodes and validates them itself.

/// What a handler is told about the task it runs for. Built by the controller, never by the model.
public struct ToolContext: Sendable {
    public var task: TaskRecord
    public var agent: AgentProfile
    /// The task's workspace folder on the host, when the user chose one. Read-only tools resolve
    /// paths inside it and nowhere else.
    public var workspace: URL?
    /// The other agents on this Mac, by name: who a task may message or delegate to.
    /// toolsets (D-043): the published toolset of the agent, resolved when the run starts.
    public var toolset: ToolsetRecord?
    public var teammates: [Teammate]
    /// p8-skills (RT-018): the agent's skills, at the versions resolved when the run started.
    public var skills: [Skill]

    public init(
        task: TaskRecord,
        agent: AgentProfile,
        workspace: URL? = nil,
        teammates: [Teammate] = [],
        toolset: ToolsetRecord? = nil,
        skills: [Skill] = []
    ) {
        self.skills = skills
        self.toolset = toolset
        self.task = task
        self.agent = agent
        self.workspace = workspace
        self.teammates = teammates
    }

    /// A teammate by exact id or by name (case-insensitive, trimmed). The name comes from the
    /// model, so it is only ever matched, never used.
    public func teammate(named text: String) -> Teammate? {
        let wanted = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = UUID(uuidString: wanted), let found = teammates.first(where: { $0.id == id }) {
            return found
        }
        return teammates.first { $0.name.compare(wanted, options: .caseInsensitive) == .orderedSame }
    }

    public var teammateNames: String {
        teammates.isEmpty ? "none" : teammates.map(\.name).joined(separator: ", ")
    }
}

public struct Teammate: Sendable, Equatable {
    public var id: UUID
    public var name: String

    public init(id: UUID, name: String) {
        self.id = id
        self.name = name
    }
}

/// What a tool call produced.
public enum ToolOutcome: Sendable, Equatable {
    /// Text handed back to the model as the tool result.
    case result(String)
    /// A failure the model may read and recover from (bad arguments, no such file). Not thrown,
    /// so the task carries on.
    case failure(String)
    /// The agent needs the user: the task goes `waiting` with this question (RT-013).
    case askUser(question: String)
    /// rt-006 (D-076): `text` is the tool result; the image (already through `ImageIntake`)
    /// reaches the model in a user message right after this turn's tool results.
    case image(text: String, ChatImage)
}

/// One tool's behaviour. Throwing is for faults the model cannot fix (the store is gone, the
/// task was cancelled); anything the model caused is a `.failure`.
public protocol ToolHandler: Sendable {
    var spec: ToolSpec { get }
    /// The spec as offered to one task: the same contract, with a description that may name what
    /// this task can reach (its teammates). `spec.requires` alone decides the grant.
    func spec(for context: ToolContext) -> ToolSpec
    func call(argumentsJSON: String, context: ToolContext) async throws -> ToolOutcome
}

extension ToolHandler {
    public func spec(for context: ToolContext) -> ToolSpec { spec }
}

/// Why the registry refused a call before any handler ran.
public enum ToolRefusal: Error, Equatable, Sendable {
    case unknownTool(String)
    case notGranted(tool: String, capability: Capability)
    case argumentsTooLarge(tool: String, limit: Int)
    case argumentsNotJSONObject(tool: String)
    /// D-129: the agent has this tool switched off.
    case switchedOff(tool: String)

    /// The text the model sees. It names the tool and the missing grant, never host detail.
    public var messageForModel: String {
        switch self {
        case .unknownTool(let name): "There is no tool named \(name)."
        case .notGranted(let tool, let capability):
            "This task has no \(capability.rawValue) grant, so \(tool) is not available."
        case .argumentsTooLarge(let tool, let limit):
            "The arguments for \(tool) are larger than \(limit) bytes."
        case .argumentsNotJSONObject(let tool): "The arguments for \(tool) must be a JSON object."
        case .switchedOff(let tool):
            "\(tool) is switched off for this agent; use another tool or ask the user."
        }
    }
}

/// Supplies tools for one task (toolsets, D-043).
public protocol ToolProvider: Sendable {
    func handlers(for context: ToolContext) -> [any ToolHandler]
}

/// The tools a process knows, and the one place a task's grants are enforced (security by grant,
/// not by prompt): a tool the task has no grant for is neither offered to the model nor run.
public struct ToolRegistry: Sendable {
    /// Largest argument payload accepted from the model.
    public static let maxArgumentBytes = 256 * 1024

    private var handlers: [String: any ToolHandler] = [:]
    private var order: [String] = []
    private var providers: [any ToolProvider] = []

    /// Tools that depend on the task (a toolset's tools). They never shadow a registered name.
    public mutating func register(provider: any ToolProvider) { providers.append(provider) }

    private func dynamic(_ context: ToolContext) -> [any ToolHandler] {
        providers.flatMap { $0.handlers(for: context) }.filter { handlers[$0.spec.name] == nil }
    }

    public init(_ handlers: [any ToolHandler] = []) {
        for handler in handlers { register(handler) }
    }

    /// Adds a tool; a later registration with the same name replaces the earlier one in place.
    public mutating func register(_ handler: any ToolHandler) {
        let name = handler.spec.name
        if handlers[name] == nil { order.append(name) }
        handlers[name] = handler
    }

    public var names: [String] { order }

    /// D-129: the agent has this tool switched off. Only tools behind a grant can be: the ones
    /// that need none (ask_user, artifacts) keep a task able to finish and ask.
    public static func isSwitchedOff(_ spec: ToolSpec, for agent: AgentProfile) -> Bool {
        spec.requires != nil && agent.disabledTools.contains(spec.name)
    }

    /// A task's effective grants: what it was given, limited to what its agent may be given. A
    /// task row that claims more than its agent allows gains nothing by it.
    public static func effectiveGrants(task: TaskRecord, agent: AgentProfile) -> Set<Capability> {
        task.grants.intersection(agent.allowedCapabilities)
    }

    /// The specs offered to the model for this task, in registration order.
    public func specs(for context: ToolContext) -> [ToolSpec] {
        let grants = Self.effectiveGrants(task: context.task, agent: context.agent)
        return (order.compactMap { handlers[$0] } + dynamic(context))
            .filter { $0.spec.requires.map(grants.contains) ?? true }
            .filter { !Self.isSwitchedOff($0.spec, for: context.agent) }
            .map { handler in
                // The grant, name and schema are the registered contract; only the wording varies.
                var spec = handler.spec
                spec.description = handler.spec(for: context).description
                return spec
            }
    }

    /// Checks a call without running it: the tool exists, the task holds its grant, and the
    /// arguments are a JSON object within the size limit.
    public func authorise(_ call: ToolCall, context: ToolContext) -> Result<any ToolHandler, ToolRefusal> {
        guard
            let handler = handlers[call.name] ?? dynamic(context).first(where: { $0.spec.name == call.name })
        else { return .failure(.unknownTool(call.name)) }
        if let needed = handler.spec.requires,
            !Self.effectiveGrants(task: context.task, agent: context.agent).contains(needed)
        {
            return .failure(.notGranted(tool: call.name, capability: needed))
        }
        if Self.isSwitchedOff(handler.spec, for: context.agent) {
            return .failure(.switchedOff(tool: call.name))
        }
        let bytes = Data(call.argumentsJSON.utf8)
        guard bytes.count <= Self.maxArgumentBytes else {
            return .failure(.argumentsTooLarge(tool: call.name, limit: Self.maxArgumentBytes))
        }
        guard (try? JSONSerialization.jsonObject(with: bytes)) is [String: Any] else {
            return .failure(.argumentsNotJSONObject(tool: call.name))
        }
        return .success(handler)
    }

    /// Authorises, then runs. A refusal comes back as a `.failure` the model can read; the caller
    /// can tell the two apart with `authorise` when it needs to audit a denial.
    public func run(_ call: ToolCall, context: ToolContext) async throws -> ToolOutcome {
        switch authorise(call, context: context) {
        case .failure(let refusal): .failure(refusal.messageForModel)
        case .success(let handler):
            try await handler.call(argumentsJSON: call.argumentsJSON, context: context)
        }
    }
}
