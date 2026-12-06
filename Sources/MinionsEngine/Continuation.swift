import Foundation
import MinionsCore

// RT-013, ST-009: Continue / follow-up. A finished task (completed, failed — including interrupted —
// or cancelled) is continued by a NEW task that starts from the earlier conversation plus the
// user's follow-up. The earlier task is never changed or re-run, and nothing continues by itself:
// `TaskQueue.continueTask` is the only way in, and only the user calls it.

/// What the user asks for when continuing a task.
public struct ContinueTask: Sendable {
    /// The new task's id.
    public var id: UUID
    /// The finished task to continue.
    public var taskID: UUID
    /// The user's follow-up message: 1…`TaskLimits.maxFollowUpBytes` bytes after trimming.
    public var followUp: String
    /// The new task's grants; nil keeps the earlier task's. Either way they are checked again.
    public var grants: Set<Capability>?
    /// A fresh budget: the earlier task's usage does not carry over.
    public var budget: TaskBudget
    /// rt-006: images sent with the follow-up (sanitised by `ImageIntake`), at most
    /// `TaskLimits.maxImagesPerMessage`.
    public var images: [ChatImage]

    public init(
        id: UUID = UUID(),
        taskID: UUID,
        followUp: String,
        grants: Set<Capability>? = nil,
        budget: TaskBudget = TaskBudget(),
        images: [ChatImage] = []
    ) {
        self.images = images
        self.id = id
        self.taskID = taskID
        self.followUp = followUp
        self.grants = grants
        self.budget = budget
    }
}

public enum ContinuationError: Error, Equatable, Sendable, LocalizedError {
    /// Only a completed, failed (including interrupted) or cancelled task can be continued.
    case notFinished(taskID: UUID, state: TaskState)
    /// A delegated task is continued through the task that delegated it (as in Minions).
    case subtask(UUID)
    case emptyFollowUp
    case followUpTooLarge(limit: Int)
    /// The earlier conversation's first request and the follow-up alone exceed the carry limit.
    case historyTooLarge(limit: Int)

    public var errorDescription: String? {
        switch self {
        case .notFinished(_, let state):
            "A \(state.rawValue) task cannot be continued yet: wait for it to finish, or cancel it."
        case .subtask:
            "A delegated task is continued by the task that delegated it. Send the follow-up there."
        case .emptyFollowUp: "Enter a follow-up message."
        case .followUpTooLarge(let limit): "A follow-up can be at most \(limit) bytes."
        case .historyTooLarge(let limit):
            "This task's first request is too large to carry into a follow-up (limit \(limit) bytes). "
                + "Start a new task instead."
        }
    }
}

/// The earlier conversation made ready to carry into a continuation, and what was changed to make
/// it fit and well formed. Counts only, so they can go into the audit and the log.
public struct CarriedHistory: Sendable, Equatable {
    public var messages: [ChatMessage]
    /// Messages left out from the middle to stay within the limit.
    public var omitted: Int
    /// Long tool results cut to `ContinuationHistory.Limits.toolResultBytes`.
    public var shortened: Int
    /// Results added for tool calls that never got one (a task that stopped mid tool call).
    public var placeholders: Int
    /// Tool results that answered no call in the carried conversation, dropped.
    public var orphans: Int

    public var changed: Bool { omitted + shortened + placeholders + orphans > 0 }
}

/// Builds the carried history. Pure: no storage, no model.
public enum ContinuationHistory {
    public struct Limits: Sendable, Equatable {
        /// All carried content (message text, tool-call names and arguments) plus the follow-up.
        public var bytes: Int
        public var messages: Int
        /// An earlier tool result longer than this is shortened (the agent's own answers already
        /// summarise it), as Minions does.
        public var toolResultBytes: Int

        public init(bytes: Int = 64 * 1024, messages: Int = 200, toolResultBytes: Int = 4_000) {
            self.bytes = bytes
            self.messages = messages
            self.toolResultBytes = toolResultBytes
        }

        public static let standard = Limits()
    }

    /// The result given to a tool call that never finished (the chat template needs one per call).
    public static let notRunResult = "Not run: the task ended before this call finished."

    /// Makes `earlier` well formed and bounded, leaving room for `followUp`:
    /// 1. every assistant tool call is followed by its result (a placeholder when the task stopped
    ///    first); results that answer no call are dropped; system messages are dropped;
    /// 2. tool results over `toolResultBytes` are shortened with a visible marker;
    /// 3. over the limits, the first turn (the original request) and the most recent whole turns
    ///    are kept and the turns between are left out. A turn is a user message, or an assistant
    ///    message with its tool results, so no call is ever separated from its result.
    /// Throws `historyTooLarge` when the first turn and the follow-up alone do not fit.
    public static func carry(
        _ earlier: [ChatMessage],
        followUp: String,
        limits: Limits = .standard
    ) throws -> CarriedHistory {
        var result = CarriedHistory(messages: [], omitted: 0, shortened: 0, placeholders: 0, orphans: 0)

        // 1 + 2: well formed, long results shortened.
        var formed: [ChatMessage] = []
        var open: [String] = []
        func closeOpen() {
            for id in open {
                formed.append(ChatMessage(role: .tool, content: notRunResult, toolCallID: id))
                result.placeholders += 1
            }
            open = []
        }
        for message in earlier {
            switch message.role {
            case .system:
                continue
            case .tool:
                guard let id = message.toolCallID, let index = open.firstIndex(of: id) else {
                    result.orphans += 1
                    continue
                }
                open.remove(at: index)
                var kept = message
                if let short = shortened(message.content, to: limits.toolResultBytes) {
                    kept.content = short
                    result.shortened += 1
                }
                formed.append(kept)
            case .user, .assistant:
                closeOpen()
                formed.append(message)
                if message.role == .assistant { open = message.toolCalls.map(\.id) }
            }
        }
        closeOpen()

        // 3: bounded by whole turns.
        var turns: [[ChatMessage]] = []
        for message in formed {
            if message.role == .tool, !turns.isEmpty {
                turns[turns.count - 1].append(message)
            } else {
                turns.append([message])
            }
        }
        let reserve = followUp.utf8.count
        let total = turns.reduce(0) { $0 + size(of: $1) }
        guard total + reserve > limits.bytes || formed.count + 1 > limits.messages else {
            result.messages = formed
            return result
        }
        guard let head = turns.first, size(of: head) + reserve <= limits.bytes,
            head.count + 1 <= limits.messages
        else { throw ContinuationError.historyTooLarge(limit: limits.bytes) }

        var bytes = size(of: head) + reserve
        var count = head.count + 1
        var tail: [[ChatMessage]] = []
        for turn in turns.dropFirst().reversed() {
            guard bytes + size(of: turn) <= limits.bytes, count + turn.count <= limits.messages else { break }
            bytes += size(of: turn)
            count += turn.count
            tail.insert(turn, at: 0)
        }
        result.messages = head + tail.flatMap { $0 }
        result.omitted = formed.count - result.messages.count
        return result
    }

    static func size(of turn: [ChatMessage]) -> Int {
        turn.reduce(0) { sum, message in
            sum + message.content.utf8.count + (message.toolCallID?.utf8.count ?? 0)
                + message.toolCalls.reduce(0) {
                    $0 + $1.id.utf8.count + $1.name.utf8.count + $1.argumentsJSON.utf8.count
                }
        }
    }

    /// The text cut at a character boundary with a marker, or nil when it is short enough.
    static func shortened(_ text: String, to limit: Int) -> String? {
        let length = text.utf8.count
        guard length > limit else { return nil }
        var cut = limit
        while cut > 0, String(text.utf8.prefix(cut)) == nil { cut -= 1 }
        let head = String(text.utf8.prefix(cut)) ?? ""
        return head + "\n[Earlier tool result shortened from \(length) bytes.]"
    }
}
