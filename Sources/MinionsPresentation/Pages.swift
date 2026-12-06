import Foundation
import MinionsCore
import MinionsEngine

// p6-pages: the logic behind the Artifacts (RT-016), Messages (RT-015) and Audit (ST-007) pages.
// The SwiftUI screens only lay these rows out.

/// Display names for the ids the pages show. Tasks are named by the first line of their request.
public struct PageNames: Sendable, Equatable {
    public var agents: [UUID: String]
    public var tasks: [UUID: String]
    public static let maxTitle = 80

    public init(agents: [UUID: String], tasks: [UUID: String]) {
        self.agents = agents
        self.tasks = tasks
    }

    public func agent(_ id: UUID) -> String { agents[id] ?? "Unknown agent" }

    public func task(_ id: UUID) -> String {
        guard let request = tasks[id] else { return "Deleted task" }
        let line = request.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.count <= Self.maxTitle { return trimmed.isEmpty ? "Untitled task" : trimmed }
        return String(trimmed.prefix(Self.maxTitle - 1)) + "…"
    }
}

// MARK: - Artifacts

public struct ArtifactRow: Identifiable, Sendable, Equatable {
    public var id: UUID
    public var name: String
    public var kind: String
    public var mediaType: String
    public var size: String
    public var agent: String
    public var taskID: UUID
    public var task: String
    public var createdAt: Date
    public var sha256: String
}

public enum ArtifactList {
    public static func rows(_ records: [ArtifactRecord], _ names: PageNames) -> [ArtifactRow] {
        records.map { record in
            ArtifactRow(
                id: record.id,
                name: record.name,
                kind: kind(name: record.name, mediaType: record.mediaType),
                mediaType: record.mediaType,
                size: ByteCountFormatter.string(fromByteCount: record.byteSize, countStyle: .file),
                agent: names.agent(record.agentID),
                taskID: record.taskID,
                task: names.task(record.taskID),
                createdAt: record.createdAt,
                sha256: record.sha256
            )
        }
    }

    /// Case-insensitive match on the name, the agent and the task; a blank query keeps all.
    public static func filter(_ rows: [ArtifactRow], query: String) -> [ArtifactRow] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return rows }
        return rows.filter { row in
            [row.name, row.agent, row.task].contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    static func kind(name: String, mediaType: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        if ext == "md" || ext == "markdown" || mediaType == "text/markdown" { return "Markdown" }
        if ext == "json" || mediaType == "application/json" { return "JSON" }
        if ext == "csv" || mediaType == "text/csv" { return "CSV" }
        if mediaType.hasPrefix("text/") || ext == "txt" { return "Text" }
        return "File"
    }

    /// Where Stage proposes to put the artifact: its own name when that is a plain file name.
    public static func suggestedPath(for name: String) -> String {
        let last = (name as NSString).lastPathComponent
        guard !last.isEmpty, !last.hasPrefix("."), WorkspaceCopy.isAllowed(last) else {
            return "artifact.txt"
        }
        return last
    }
}

public enum ArtifactPreview: Sendable, Equatable {
    /// Shown through `SafeMarkdown` (no raw HTML, links as text).
    case markdown(String)
    case text(String)
    /// Not UTF-8 text: only Save As… is offered.
    case binary(Int)
    case tooLarge(Int)

    public static let maxBytes = 1024 * 1024

    public static func make(_ data: Data, name: String, mediaType: String) -> ArtifactPreview {
        guard data.count <= maxBytes else { return .tooLarge(data.count) }
        guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
            return .binary(data.count)
        }
        return ArtifactList.kind(name: name, mediaType: mediaType) == "Markdown"
            ? .markdown(text) : .text(text)
    }
}

// MARK: - Messages

public struct MessageRow: Identifiable, Sendable, Equatable {
    public var id: UUID
    public var fromID: UUID
    public var toID: UUID
    public var from: String
    public var to: String
    public var text: String
    public var attachments: [String]
    public var taskID: UUID
    public var task: String
    public var createdAt: Date
}

public enum MessageList {
    public static func rows(
        _ messages: [AgentMessage],
        _ names: PageNames,
        artifacts: [UUID: String]
    ) -> [MessageRow] {
        messages.map { message in
            MessageRow(
                id: message.id,
                fromID: message.senderAgentID,
                toID: message.recipientAgentID,
                from: names.agent(message.senderAgentID),
                to: names.agent(message.recipientAgentID),
                text: message.text,
                attachments: message.artifactIDs.map { artifacts[$0] ?? "Deleted artifact" },
                taskID: message.senderTaskID,
                task: names.task(message.senderTaskID),
                createdAt: message.createdAt
            )
        }
    }

    /// Messages an agent sent or received; nil keeps all.
    public static func filter(_ rows: [MessageRow], agent: UUID?) -> [MessageRow] {
        guard let agent else { return rows }
        return rows.filter { $0.fromID == agent || $0.toID == agent }
    }
}

// MARK: - Audit

public struct AuditRow: Identifiable, Sendable, Equatable {
    public var id: Int64
    public var time: Date
    public var actor: String
    public var action: String
    public var outcome: AuditOutcome
    public var taskID: UUID?
    public var task: String?
    public var detail: String
}

public struct AuditFilterDraft: Sendable, Equatable {
    public var action: AuditAction?
    public var outcome: AuditOutcome?
    public var taskID: UUID?

    public init() {}

    public var filter: AuditFilter { AuditFilter(taskID: taskID, action: action, outcome: outcome) }
    public var isActive: Bool { action != nil || outcome != nil || taskID != nil }
}

public enum AuditPage {
    public static let pageSize = 200

    public static func rows(_ entries: [AuditEntry], _ names: PageNames) -> [AuditRow] {
        entries.map { entry in
            AuditRow(
                id: entry.sequence,
                time: Date(timeIntervalSince1970: Double(entry.timestampMs) / 1000),
                actor: actor(entry.actor),
                action: title(entry.action),
                outcome: entry.outcome,
                taskID: entry.taskID,
                task: entry.taskID.map(names.task),
                detail: detail(entry.detail)
            )
        }
    }

    /// "tool_call" → "Tool call".
    public static func title(_ action: AuditAction) -> String {
        let words = action.rawValue.split(separator: "_").joined(separator: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    static func actor(_ actor: AuditActor) -> String {
        switch actor {
        case .agent(_, let name): name
        case .user: "You"
        case .system: "MLX-Minions"
        }
    }

    /// Keys in order, values as written. Details are content-free by design (names, ids, counts).
    static func detail(_ detail: AuditDetail) -> String {
        detail.values.sorted { $0.key < $1.key }.map { key, value in
            let text: String =
                switch value {
                case .null: "none"
                case .bool(let b): b ? "yes" : "no"
                case .int(let i): String(i)
                case .string(let s): s
                }
            return "\(key): \(text)"
        }.joined(separator: " · ")
    }

    /// The sequence to load older entries before; nil when nothing is shown yet.
    public static func before(shown ids: [Int64]) -> Int64? { ids.min() }

    public static func summary(_ verification: AuditVerification) -> (intact: Bool, text: String) {
        guard let broken = verification.firstBreak else {
            let head = String(verification.head.description.prefix(12))
            return (true, "Chain intact: \(verification.entryCount) entries checked. Head \(head)…")
        }
        let why =
            switch broken.reason {
            case .gap: "entries before it are missing"
            case .reordered: "it is out of order"
            case .brokenLink: "it does not link to the entry before it"
            case .hashMismatch: "its content does not match its hash"
            case .malformed: "it cannot be read"
            }
        return (false, "Chain broken at entry \(broken.sequence): \(why).")
    }
}
