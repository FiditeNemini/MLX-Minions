import Foundation

// RT-015: messages between local agents. Pure value types and the bounds for everything a model
// can influence. A message never starts or authorises work: the recipient reads it only while
// carrying out a task of its own, as untrusted context.

/// One delivered message. The sender is the agent running `senderTaskID`, captured by the
/// controller: a model cannot choose who it writes as.
public struct AgentMessage: Sendable, Codable, Hashable, Identifiable {
    public var id: UUID
    public var senderAgentID: UUID
    public var senderTaskID: UUID
    public var recipientAgentID: UUID
    public var text: String
    /// Artifacts attached by the sender; delivery lets the recipient's tasks read them.
    public var artifactIDs: [UUID]
    public var createdAt: Date

    public init(
        id: UUID,
        senderAgentID: UUID,
        senderTaskID: UUID,
        recipientAgentID: UUID,
        text: String,
        artifactIDs: [UUID] = [],
        createdAt: Date
    ) {
        self.id = id
        self.senderAgentID = senderAgentID
        self.senderTaskID = senderTaskID
        self.recipientAgentID = recipientAgentID
        self.text = text
        self.artifactIDs = artifactIDs
        self.createdAt = createdAt
    }
}

public struct NewAgentMessage: Sendable, Equatable {
    public var senderAgentID: UUID
    public var senderTaskID: UUID
    public var recipientAgentID: UUID
    public var text: String
    public var artifactIDs: [UUID]

    public init(
        senderAgentID: UUID,
        senderTaskID: UUID,
        recipientAgentID: UUID,
        text: String,
        artifactIDs: [UUID] = []
    ) {
        self.senderAgentID = senderAgentID
        self.senderTaskID = senderTaskID
        self.recipientAgentID = recipientAgentID
        self.text = text
        self.artifactIDs = artifactIDs
    }
}

/// Minions' bounds (docs/MESSAGING.md), kept as they are.
public enum MessageRules {
    /// A message is 1...4096 UTF-8 bytes and not blank.
    public static let maxBytes = 4096
    /// Messages one task may send.
    public static let maxPerTask = 32
    /// Messages kept in all; sends fail visibly at capacity, nothing is evicted.
    public static let maxRetained = 4096
    public static let maxAttachments = 4
    /// What `read_messages` returns: the newest few.
    public static let inboxPage = 10
}

public enum MessageError: Error, Equatable, Sendable, LocalizedError {
    case empty
    case tooLong(limit: Int)
    case tooManyAttachments(limit: Int)
    case duplicateAttachment
    case toSelf
    case unknownRecipient(UUID)
    case unknownSender
    case taskLimitReached(limit: Int)
    case storeFull(limit: Int)

    public var errorDescription: String? {
        switch self {
        case .empty: "A message cannot be empty."
        case .tooLong(let limit): "A message can be at most \(limit) bytes."
        case .tooManyAttachments(let limit): "A message can carry at most \(limit) artifacts."
        case .duplicateAttachment: "An artifact is attached twice."
        case .toSelf: "An agent cannot message itself."
        case .unknownRecipient: "There is no such teammate."
        case .unknownSender: "The sending task or agent no longer exists."
        case .taskLimitReached(let limit): "This task has already sent \(limit) messages."
        case .storeFull(let limit):
            "Message storage is full (\(limit) messages); the user must clear delivered messages first."
        }
    }
}
