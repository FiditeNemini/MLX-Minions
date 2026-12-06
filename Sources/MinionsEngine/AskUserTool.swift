import Foundation
import MinionsCore

// RT-013: the agent asks the user something and the task waits for the answer. Needs no grant: it
// reaches nothing but the user who started the task.

public struct AskUserTool: ToolHandler {
    /// Longest question shown to the user, in UTF-8 bytes.
    public static let maxQuestionBytes = 4_000

    public init() {}

    public var spec: ToolSpec {
        BuiltinTools.spec("ask_user")
    }

    private struct Args: Decodable { var question: String }

    public func call(argumentsJSON: String, context: ToolContext) async throws -> ToolOutcome {
        guard let args = try? JSONDecoder().decode(Args.self, from: Data(argumentsJSON.utf8)) else {
            return .failure("Expected {\"question\": string}.")
        }
        let question = args.question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return .failure("The question is empty.") }
        guard question.utf8.count <= Self.maxQuestionBytes else {
            return .failure("The question is longer than \(Self.maxQuestionBytes) bytes; ask a shorter one.")
        }
        return .askUser(question: question)
    }
}
