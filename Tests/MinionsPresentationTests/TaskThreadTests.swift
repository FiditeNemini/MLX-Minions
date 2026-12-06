import Foundation
import MinionsCore
import Testing

@testable import MinionsPresentation

// p6-tasks (D-013 C): a task as a thread — the request, reasoning collapsed, tool calls paired
// with their results, the agent's text, a question answered in place, and how it ended.

private let agentID = UUID()
private let taskID = UUID()

private func record(
    _ state: TaskState,
    answer: String? = nil,
    failure: String? = nil,
    continues: UUID? = nil
) -> TaskRecord {
    TaskRecord(
        id: taskID,
        agentID: agentID,
        request: "Find the failing test",
        state: state,
        createdAt: Date(timeIntervalSince1970: 0),
        updatedAt: Date(timeIntervalSince1970: 1),
        failureReason: failure,
        finalAnswer: answer,
        continuesTaskID: continues
    )
}

private func step(
    _ n: Int,
    _ kind: TaskStepKind,
    _ content: String,
    tool: String? = nil,
    call: String? = nil
) -> TaskStep {
    TaskStep(
        id: UUID(),
        taskID: taskID,
        sequence: n,
        kind: kind,
        content: content,
        toolName: tool,
        toolCallID: call,
        createdAt: Date(timeIntervalSince1970: TimeInterval(n))
    )
}

private func detail(_ task: TaskRecord, _ steps: [TaskStep]) -> TaskDetail {
    TaskDetail(task: task, steps: steps, messages: [])
}

@Suite struct TaskThreadTests {
    // A notice (a staged artifact, an unreadable tool call) is shown as a line, never folded
    // away as reasoning.
    @Test func eventStepsAreNoticesNotReasoning() {
        let thread = TaskThread(
            detail(
                record(.completed, answer: "done"),
                [
                    step(1, .note, "thinking"),
                    step(2, .event, "You staged the artifact a.md as a.md for review."),
                ]
            )
        )
        #expect(thread.items.map(\.kindName) == ["request", "reasoning", "notice", "message"])
        #expect(
            thread.items[2]
                == .notice(id: thread.items[2].id, text: "You staged the artifact a.md as a.md for review.")
        )
    }

    @Test func aFinishedTaskReadsTopToBottom() {
        let thread = TaskThread(
            detail(
                record(.completed, answer: "It is test_parse."),
                [
                    step(1, .note, "I should list the tests."),
                    step(2, .toolCall, #"{"path":"Tests"}"#, tool: "list_files", call: "c1"),
                    step(3, .toolResult, #"{"files":["a.swift"]}"#, tool: "list_files", call: "c1"),
                    step(4, .note, "Now answer."),
                    step(5, .modelTurn, "It is test_parse."),
                ]
            )
        )
        #expect(
            thread.items.map(\.kindName) == ["request", "reasoning", "tool", "reasoning", "message"]
        )
        guard case .tool(_, let name, let arguments, let result) = thread.items[2] else {
            Issue.record("expected a tool row")
            return
        }
        #expect(name == "list_files")
        #expect(arguments == #"path: "Tests""#)
        #expect(result == #"{"files":["a.swift"]}"#)
        // The last text is the final answer: shown once, marked as the answer.
        guard case .message(_, let text, let isFinal) = thread.items[4] else {
            Issue.record("expected the answer")
            return
        }
        #expect(text == "It is test_parse." && isFinal)
        #expect(thread.pendingQuestion == nil)
        #expect(thread.outcome == nil)
    }

    @Test func aFinalAnswerNotInTheStepsIsAdded() {
        let thread = TaskThread(
            detail(record(.completed, answer: "Done."), [step(1, .modelTurn, "Working.")])
        )
        #expect(thread.items.map(\.kindName) == ["request", "message", "message"])
        guard case .message(_, "Done.", true) = thread.items.last else {
            Issue.record("expected the final answer last")
            return
        }
    }

    @Test func aRunningToolHasNoResultYet() {
        let thread = TaskThread(
            detail(
                record(.running),
                [step(1, .toolCall, #"{"command":"swift test"}"#, tool: "run_command", call: "c9")]
            )
        )
        guard case .tool(_, "run_command", _, nil) = thread.items.last else {
            Issue.record("expected a pending tool row")
            return
        }
    }

    @Test func aWaitingQuestionIsPendingUntilAnswered() {
        let asked = TaskThread(detail(record(.waiting), [step(1, .question, "Which branch?")]))
        #expect(asked.pendingQuestion?.text == "Which branch?")
        guard case .question(_, "Which branch?", nil) = asked.items.last else {
            Issue.record("expected an open question")
            return
        }
        let answered = TaskThread(
            detail(record(.running), [step(1, .question, "Which branch?"), step(2, .answer, "main")])
        )
        #expect(answered.pendingQuestion == nil)
        guard case .question(_, _, "main") = answered.items.last else {
            Issue.record("expected the answer folded into the question")
            return
        }
        #expect(answered.items.count == 2)
    }

    @Test func theAskUserCallIsShownOnlyAsTheQuestion() {
        let thread = TaskThread(
            detail(
                record(.running),
                [
                    step(1, .toolCall, #"{"question":"Which branch?"}"#, tool: "ask_user", call: "q1"),
                    step(2, .question, "Which branch?"),
                    step(3, .answer, "main"),
                    step(4, .toolResult, #"{"answer":"main"}"#, tool: "ask_user", call: "q1"),
                ]
            )
        )
        #expect(thread.items.map(\.kindName) == ["request", "question"])
    }

    @Test func aWaitingTaskWithoutAQuestionIsWaitingForSubtasks() {
        let thread = TaskThread(
            detail(record(.waiting), [step(1, .toolCall, "{}", tool: "wait_for_task", call: "w")])
        )
        #expect(thread.pendingQuestion == nil)
    }

    @Test func howItEndedIsSaid() {
        #expect(
            TaskThread(detail(record(.failed, failure: "budget: steps"), [])).outcome
                == .failed("budget: steps")
        )
        #expect(TaskThread(detail(record(.cancelled), [])).outcome == .cancelled)
        #expect(TaskThread(detail(record(.failed), [])).outcome == .failed("The task failed."))
    }

    @Test func aFollowUpSaysWhatItContinues() {
        let earlier = UUID()
        let thread = TaskThread(detail(record(.queued, continues: earlier), []))
        guard case .request(_, _, let continues) = thread.items.first else {
            Issue.record("expected the request first")
            return
        }
        #expect(continues == earlier)
    }

    @Test func argumentsAreSummarisedOnOneShortLine() {
        #expect(ToolArguments.summary(#"{"b":2,"a":"x"}"#) == #"a: "x", b: 2"#)
        #expect(ToolArguments.summary("{}") == "")
        #expect(ToolArguments.summary("not json") == "not json")
        let long = ToolArguments.summary(#"{"q":""# + String(repeating: "z", count: 500) + #""}"#)
        #expect(long.count <= ToolArguments.maxSummary && long.hasSuffix("…"))
        #expect(ToolArguments.summary("{\"a\":\"line1\\nline2\"}") == #"a: "line1 line2""#)
    }
}

// rt-006 (D-076): images show in the thread: the request's with the request, a tool's after
// the turn that asked for them; a follow-up shows only its own.
@Suite struct TaskThreadImageTests {
    private func image(_ name: String) -> ChatImage {
        ChatImage(
            file: URL(fileURLWithPath: "/tmp/\(name).png"),
            mediaType: "image/png",
            width: 10,
            height: 10,
            source: name
        )
    }

    private func message(
        _ n: Int,
        _ role: ChatMessage.Role,
        _ text: String,
        images: [ChatImage] = [],
        at time: TimeInterval
    ) -> TaskMessage {
        TaskMessage(
            taskID: taskID,
            sequence: n,
            role: role,
            content: text,
            images: images,
            createdAt: Date(timeIntervalSince1970: time)
        )
    }

    @Test func requestImagesComeFromTheRequestMessage() {
        let thread = TaskThread(
            TaskDetail(
                task: record(.completed, answer: "A red circle."),
                steps: [],
                messages: [
                    message(1, .user, "Find the failing test", images: [image("attached: a.png")], at: 0)
                ]
            )
        )
        #expect(thread.requestImages.map(\.source) == ["attached: a.png"])
        #expect(thread.items.map(\.kindName) == ["request", "message"])
    }

    @Test func viewedImagesFollowTheToolThatShowedThem() {
        let viewed = image("view_image: plots/a.png")
        let thread = TaskThread(
            TaskDetail(
                task: record(.completed, answer: "done"),
                steps: [
                    step(1, .toolCall, #"{"path":"plots/a.png"}"#, tool: "view_image", call: "c1"),
                    step(2, .toolResult, "Showing plots/a.png", tool: "view_image", call: "c1"),
                    step(4, .modelTurn, "done"),
                ],
                messages: [
                    message(1, .user, "Find the failing test", at: 0),
                    message(2, .assistant, "", at: 1),
                    message(3, .tool, "Showing plots/a.png", at: 2),
                    message(4, .user, "Here is the image you asked to see", images: [viewed], at: 3),
                ]
            )
        )
        #expect(thread.items.map(\.kindName) == ["request", "tool", "images", "message"])
        #expect(thread.items[2] == .images(id: thread.items[2].id, images: [viewed]))
        #expect(thread.requestImages.isEmpty)
    }

    @Test func aFollowUpShowsOnlyItsOwnImages() {
        var task = record(.completed, answer: "ok", continues: UUID())
        task.request = "Now the blue one"
        let thread = TaskThread(
            TaskDetail(
                task: task,
                steps: [step(1, .modelTurn, "ok")],
                messages: [
                    message(1, .user, "Find the failing test", images: [image("attached: old.png")], at: 0),
                    message(2, .user, "Here is the image", images: [image("view_image: old.png")], at: 0.5),
                    message(3, .assistant, "earlier answer", at: 0.6),
                    message(4, .user, "Now the blue one", images: [image("attached: blue.png")], at: 0.7),
                ]
            )
        )
        #expect(thread.requestImages.map(\.source) == ["attached: blue.png"])
        #expect(!thread.items.contains { $0.kindName == "images" })
    }
}
