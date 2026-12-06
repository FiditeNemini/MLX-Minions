import Foundation
import MinionsCore

/// RT-015: durable messages between local agents. There is no broker in this build, so a message
/// is delivered when its insert commits: the stored row is the recipient's inbox entry, and there
/// is no second copy that could differ from it.
public protocol MessageStore: Sendable {
    /// Validates the bounds in `MessageRules` and stores the message. Throws `MessageError`.
    func send(_ new: NewAgentMessage) async throws -> AgentMessage

    /// The agent's newest messages, newest first, at most `limit` (clamped to 1...100).
    func inbox(agentID: UUID, limit: Int) async throws -> [AgentMessage]

    /// Whether a delivered message to `agentID` carries this artifact (the read rule for
    /// attachments).
    func isShared(artifactID: UUID, withAgent agentID: UUID) async throws -> Bool

    /// Messages a task has sent, oldest first.
    func sent(byTask taskID: UUID) async throws -> [AgentMessage]

    /// Every message, newest first, at most `limit` (clamped to 1...1000): the Messages page.
    func recent(limit: Int) async throws -> [AgentMessage]
}
