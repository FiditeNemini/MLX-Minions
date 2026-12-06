import Foundation
import MinionsCore
import MinionsEngine

/// The composer's grant chips: what the user turns on for one task (D-013 C).
public enum GrantChip: String, CaseIterable, Identifiable, Sendable {
    case workspace, edits, sandbox, web, onion, messaging, delegation, improvement

    public var id: String { rawValue }

    public var capabilities: Set<Capability> {
        switch self {
        case .workspace: [.workspaceRead]
        case .edits: [.proposeEdits]
        case .sandbox: [.sandbox]
        case .web: [.webSearch, .webFetch]
        case .onion: [.webOnion]
        case .messaging: [.messaging]
        case .delegation: [.delegation]
        case .improvement: [.improvement]
        }
    }

    public var title: String {
        switch self {
        case .workspace: "Workspace"
        case .edits: "Edits"
        case .sandbox: "Sandbox"
        case .web: "Web"
        case .onion: "Onion"
        case .messaging: "Messaging"
        case .delegation: "Delegation"
        case .improvement: "Improvement"
        }
    }

    public var symbol: String {
        switch self {
        case .workspace: "folder"
        case .edits: "pencil"
        case .sandbox: "shippingbox"
        case .web: "globe"
        case .onion: "lock.shield"
        case .messaging: "bubble.left.and.bubble.right"
        case .delegation: "person.2.wave.2"
        case .improvement: "wand.and.stars"
        }
    }

    /// What the chip lets the agent do, after "isn't allowed to".
    var verb: String {
        switch self {
        case .workspace: "read a workspace folder"
        case .edits: "propose changes to the folder's files"
        case .sandbox: "run commands in a sandbox"
        case .web: "use the web"
        case .onion: "open onion sites"
        case .messaging: "message other agents"
        case .delegation: "hand work to other agents"
        case .improvement: "read improvement records and propose changes"
        }
    }
}

public enum ChipAvailability: Equatable, Sendable {
    case available
    case unavailable(String)
}

public enum DraftError: Error, Equatable {
    case notReady([String])
}

/// A new task being written. Offers only what `TaskQueue.submit` would accept; the queue checks
/// again (the controller enforces grants, never the composer).
public struct TaskDraft: Sendable {
    public var agent: AgentProfile? {
        didSet { grants = grants.intersection(agent?.allowedCapabilities ?? []) }
    }
    public var request = ""
    public private(set) var grants: Set<Capability> = []
    public var workspace: URL?
    /// The kind of work; picks the model profile (RT-007).
    public var taskType: TaskType = .general
    /// UAT 26 Nov: the project to file the task under (blank: none).
    public var project = ""
    /// rt-006: images attached to the request (already through `ImageIntake`).
    public var images: [ChatImage] = []
    public var webEnabled: Bool {
        didSet {
            if !webEnabled { grants.subtract(GrantChip.web.capabilities.union(GrantChip.onion.capabilities)) }
        }
    }
    /// D-056: whether the MLX-Minions exit runs Tor, so onion sites can be opened.
    public var onionEnabled = false {
        didSet { if !onionEnabled { grants.subtract(GrantChip.onion.capabilities) } }
    }

    public init(agent: AgentProfile?, webEnabled: Bool) {
        self.agent = agent
        self.webEnabled = webEnabled
    }

    public func availability(_ chip: GrantChip) -> ChipAvailability {
        guard let agent else { return .unavailable("Choose an agent first.") }
        guard chip.capabilities.isSubset(of: agent.allowedCapabilities) else {
            return .unavailable("\(agent.name) isn't allowed to \(chip.verb).")
        }
        if (chip == .web || chip == .onion) && !webEnabled {
            return .unavailable("Web access is switched off (Settings ▸ Web).")
        }
        if chip == .onion && !onionEnabled {
            return .unavailable("Onion sites need the MLX-Minions exit with Tor (Settings ▸ Web ▸ Exit).")
        }
        if chip == .onion && !GrantChip.web.capabilities.isSubset(of: agent.allowedCapabilities) {
            return .unavailable("\(agent.name) isn't allowed to use the web.")
        }
        return .available
    }

    public func isOn(_ chip: GrantChip) -> Bool { chip.capabilities.isSubset(of: grants) }

    public mutating func toggle(_ chip: GrantChip) {
        guard availability(chip) == .available else { return }
        if isOn(chip) {
            grants.subtract(chip.capabilities)
            // Onion sites are opened by web_fetch: no Web, no Onion.
            if chip == .web { grants.subtract(GrantChip.onion.capabilities) }
        } else {
            grants.formUnion(chip.capabilities)
            if chip == .onion { grants.formUnion(GrantChip.web.capabilities) }
        }
    }

    /// p8-templates (RT-019): fills the draft from a template. A deleted agent leaves the choice
    /// to the user; grants go through the same rules as the chips (allowance, web switch).
    public mutating func apply(_ template: TaskTemplate, agents: [AgentProfile]) {
        agent = agents.first { $0.id == template.agentID }
        request = template.request
        taskType = template.taskType
        workspace = template.workspacePath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        grants = []
        for chip in GrantChip.allCases where chip.capabilities.isSubset(of: template.grants) {
            toggle(chip)
        }
    }

    private var trimmedRequest: String { request.trimmingCharacters(in: .whitespacesAndNewlines) }

    public var problems: [String] {
        var out: [String] = []
        if agent == nil { out.append("Choose an agent.") }
        if trimmedRequest.isEmpty {
            out.append("Say what the task is.")
        } else if trimmedRequest.utf8.count > TaskLimits.maxRequestBytes {
            out.append("The request is too long.")
        }
        if grants.contains(.workspaceRead) && workspace == nil {
            out.append("Choose a folder for workspace access.")
        }
        do { _ = try TaskProject.normalize(project) } catch {
            out.append(error.errorDescription ?? "Check the project name.")
        }
        return out
    }

    public func newTask(budget: TaskBudget = TaskBudget()) throws(DraftError) -> NewTask {
        guard problems.isEmpty, let agent else { throw .notReady(problems) }
        return NewTask(
            agentID: agent.id,
            request: trimmedRequest,
            grants: grants,
            budget: budget,
            workspace: workspace,
            taskType: taskType,
            project: try? TaskProject.normalize(project),
            images: images
        )
    }
}

/// A follow-up for Continue (RT-013).
public struct FollowUpDraft: Sendable {
    public var text: String
    /// rt-006: images sent with the follow-up (already cleaned by `ImageIntake`).
    public var images: [ChatImage]

    public init(text: String = "", images: [ChatImage] = []) {
        self.text = text
        self.images = images
    }

    /// Continue is offered for a finished task the user started (not a subtask).
    public static func canContinue(_ task: TaskRecord) -> Bool {
        task.state.isTerminal && task.parentID == nil
    }

    public var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    public var problems: [String] {
        if trimmed.isEmpty { return ["Write a follow-up."] }
        if trimmed.utf8.count > TaskLimits.maxFollowUpBytes { return ["The follow-up is too long."] }
        return []
    }
}

/// An answer to the agent's question (`ask_user`).
public struct AnswerDraft: Sendable {
    public var text: String

    public init(text: String = "") { self.text = text }

    public var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    public var problems: [String] { trimmed.isEmpty ? ["Write an answer."] : [] }
}

// D-070 (user, 25 Nov: "warn and stop"): an agent asked about a website without the Web grant
// spent its whole budget trying to get out of its offline sandbox. Say so before it starts.
extension TaskDraft {
    /// A warning when the request names a website the task won't be able to open; nil otherwise.
    public var webWarning: String? {
        guard let agent, !grants.contains(.webFetch), let site = Self.website(in: request) else { return nil }
        if !agent.allowedCapabilities.contains(.webFetch) {
            return
                "This mentions \(site), but \(agent.name) isn't allowed web access (Agents page), so it can't open it."
        }
        if !webEnabled {
            return
                "This mentions \(site), but web access is switched off (Settings ▸ Web), so the agent can't open it."
        }
        return
            "This mentions \(site), but the task has no Web grant, so the agent can't open it. Turn on Web below."
    }

    private static let sitePattern = try? NSRegularExpression(
        pattern:
            #"https?://([^\s/'"<>]+)|\b((?:www\.)?[a-z0-9-]+(?:\.[a-z0-9-]+)*\.(?:com|net|org|io|ai|dev|app|co|nz|uk|au|us|ca|de|fr|news|info|gov|edu|tv|me|ie|nl|jp|in)(?:\.[a-z]{2})?)\b"#,
        options: [.caseInsensitive]
    )

    /// The first website (host) named in `text`: a URL's host, or a bare domain like stuff.co.nz.
    public static func website(in text: String) -> String? {
        guard let regex = sitePattern else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range) else { return nil }
        for group in [1, 2] {
            if let span = Range(match.range(at: group), in: text) { return String(text[span]).lowercased() }
        }
        return nil
    }
}
