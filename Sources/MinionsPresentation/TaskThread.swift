import Foundation
import MinionsCore

/// A task as a thread (D-013, option C): the request, the agent's reasoning (shown collapsed),
/// tool calls paired with their results, the agent's text, questions with their answers folded in,
/// and how it ended. Built from a `TaskDetail` read from the store; the view only lays it out.
public struct TaskThread: Equatable, Sendable {
    public enum Item: Equatable, Sendable, Identifiable {
        /// The user's request; `continues` names the earlier task of a follow-up.
        case request(id: String, text: String, continues: UUID?)
        case reasoning(id: String, text: String)
        /// A call and, once it has come back, its result.
        case tool(id: String, name: String, arguments: String, result: String?)
        /// The agent's text; `isFinal` marks the task's answer.
        case message(id: String, text: String, isFinal: Bool)
        case question(id: String, text: String, answer: String?)
        /// A notice from MLX-Minions or the user (`TaskStepKind.event`).
        case notice(id: String, text: String)
        /// rt-006: images a tool showed the model (`view_image`), after the turn that asked.
        case images(id: String, images: [ChatImage])

        public var id: String {
            switch self {
            case .request(let id, _, _), .reasoning(let id, _), .tool(let id, _, _, _),
                .message(let id, _, _), .question(let id, _, _), .notice(let id, _), .images(let id, _):
                id
            }
        }

        /// A short name for tests and accessibility identifiers.
        public var kindName: String {
            switch self {
            case .request: "request"
            case .reasoning: "reasoning"
            case .tool: "tool"
            case .message: "message"
            case .question: "question"
            case .notice: "notice"
            case .images: "images"
            }
        }
    }

    public enum Outcome: Equatable, Sendable {
        case failed(String)
        case cancelled
    }

    public struct Question: Equatable, Sendable {
        public var stepID: String
        public var text: String
    }

    static let askUserTool = "ask_user"

    public let task: TaskRecord
    public let items: [Item]
    /// rt-006: the images sent with this task's request (a follow-up: only its own).
    public let requestImages: [ChatImage]
    /// The question the task is waiting on, if it waits for the user (not for a subtask).
    public let pendingQuestion: Question?
    public let outcome: Outcome?

    public init(_ detail: TaskDetail) {
        let task = detail.task
        self.task = task
        var items: [Item] = [
            .request(id: "request", text: task.request, continues: task.continuesTaskID)
        ]
        var toolIndex: [String: Int] = [:]
        var openQuestion: Int?
        // The request is the last user message holding the task's request text (a follow-up's
        // conversation starts with the earlier task's); images after it came from tools.
        let messages = detail.messages.sorted { $0.sequence < $1.sequence }
        let requestMessage = messages.last { $0.role == .user && $0.content == task.request }
        requestImages = requestMessage?.images ?? []
        var shown = messages.filter {
            $0.role == .user && !$0.images.isEmpty && $0.sequence > (requestMessage?.sequence ?? Int.max)
        }
        func showImages(before time: Date?) {
            while let next = shown.first, time.map({ next.createdAt < $0 }) ?? true {
                items.append(.images(id: next.id.uuidString, images: next.images))
                shown.removeFirst()
            }
        }
        for step in detail.steps.sorted(by: { $0.sequence < $1.sequence }) {
            showImages(before: step.createdAt)
            // `ask_user` is shown as its question (and answer), not as a tool row.
            if (step.kind == .toolCall || step.kind == .toolResult) && step.toolName == Self.askUserTool {
                continue
            }
            let id = step.id.uuidString
            switch step.kind {
            case .note:
                items.append(.reasoning(id: id, text: step.content))
            case .event:
                items.append(.notice(id: id, text: step.content))
            case .modelTurn:
                items.append(.message(id: id, text: step.content, isFinal: false))
            case .toolCall:
                if let call = step.toolCallID { toolIndex[call] = items.count }
                items.append(
                    .tool(
                        id: id,
                        name: step.toolName ?? "tool",
                        arguments: ToolArguments.summary(step.content),
                        result: nil
                    )
                )
            case .toolResult:
                if let call = step.toolCallID, let index = toolIndex[call],
                    case .tool(let callID, let name, let arguments, nil) = items[index]
                {
                    items[index] = .tool(id: callID, name: name, arguments: arguments, result: step.content)
                } else {
                    items.append(
                        .tool(id: id, name: step.toolName ?? "tool", arguments: "", result: step.content)
                    )
                }
            case .question:
                openQuestion = items.count
                items.append(.question(id: id, text: step.content, answer: nil))
            case .answer:
                if let index = openQuestion, case .question(let qid, let text, nil) = items[index] {
                    items[index] = .question(id: qid, text: text, answer: step.content)
                    openQuestion = nil
                }
            }
        }

        showImages(before: nil)

        if task.state == .completed,
            let answer = task.finalAnswer?.trimmingCharacters(in: .whitespacesAndNewlines),
            !answer.isEmpty
        {
            if let last = items.lastIndex(where: { $0.kindName == "message" }),
                case .message(let id, let text, _) = items[last],
                text.trimmingCharacters(in: .whitespacesAndNewlines) == answer
            {
                items[last] = .message(id: id, text: text, isFinal: true)
            } else {
                items.append(.message(id: "final", text: answer, isFinal: true))
            }
        }
        self.items = items

        if task.state == .waiting, let index = openQuestion,
            case .question(let id, let text, nil) = items[index]
        {
            pendingQuestion = Question(stepID: id, text: text)
        } else {
            pendingQuestion = nil
        }

        switch task.state {
        case .failed:
            let reason = task.failureReason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            outcome = .failed(reason.isEmpty ? "The task failed." : reason)
        case .cancelled: outcome = .cancelled
        default: outcome = nil
        }
    }
}

/// A tool call's JSON arguments as one short line: `key: value`, keys sorted.
public enum ToolArguments {
    public static let maxSummary = 160

    public static func summary(_ json: String) -> String {
        let text: String
        if let data = json.data(using: .utf8),
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        {
            text = object.keys.sorted().map { key in "\(key): \(render(object[key] as Any))" }
                .joined(separator: ", ")
        } else {
            text = json
        }
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count <= maxSummary ? flat : String(flat.prefix(maxSummary - 1)) + "…"
    }

    private static func render(_ value: Any) -> String {
        switch value {
        case let string as String: "\"\(string)\""
        case let number as NSNumber:
            CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "true" : "false") : "\(number)"
        case is NSNull: "null"
        default:
            (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "…"
        }
    }
}
