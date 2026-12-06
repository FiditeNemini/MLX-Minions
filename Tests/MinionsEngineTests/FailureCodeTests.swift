import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Testing

// Track A (BUG-06, D-111): failures carry a fixed code into the audit log, never their text.
struct FailureCodeTests {
    @Test(arguments: [
        (interruptedTaskReason, FailureCode.interrupted),
        ("budget: step limit reached", .stepLimit),
        ("budget: token limit reached", .tokenLimit),
        ("budget: time limit reached", .timeLimit),
        ("could not start: the store is gone", .couldNotStart),
        (AgentLoop.repeatedFailureReason, .repeatedFailingCall),
        ("the agent no longer exists", .agentMissing),
        ("the agent's toolset Rust isn't published (Toolsets page)", .toolsetUnpublished),
        ("the agent's skill Notes no longer exists (Skills page)", .skillMissing),
        ("the model's tool calls could not be read: bad JSON", .unreadableToolCalls),
        ("the model returned nothing", .emptyReply),
        (ModelChoice.noModelReason, .modelUnavailable),
        (
            "Coder's model Qwen isn't installed. Choose another for Coder on the Agents page, or install it.",
            .modelUnavailable
        ),
        ("Something nobody planned for", .error),
    ])
    func eachLoopReasonHasItsCode(reason: String, code: FailureCode) {
        #expect(FailureCode.classify(reason) == code)
    }

    @Test func noReasonIsAnError() {
        #expect(FailureCode.classify(nil) == .error)
        #expect(FailureCode.allCases.allSatisfy { !$0.summary.isEmpty })
    }

    @Test(arguments: [
        ("Expected {\"query\": string?}.", ToolFailureCode.badArguments),
        ("limit must be 1 to 20.", .badArguments),
        ("Unknown outcome maybe: use failed, completed, cancelled or any.", .badArguments),
        ("The query is limited to 200 bytes.", .tooLarge),
        ("There is no task with that id.", .notFound),
        ("No such file or folder: x.txt.", .notFound),
        ("The command timed out after 120 s.", .timeout),
        ("The read_file tool failed: disk gone", .threw),
        ("You can't propose changes to yourself; propose for another agent.", .refused),
        ("Something else", .other),
    ])
    func toolFailuresHaveACode(text: String, code: ToolFailureCode) {
        #expect(ToolFailureCode.classify(text) == code)
    }

    @Test func aStepLimitFailureAndAFailedToolCallAreAuditedWithCodes() async throws {
        let rig = try await Rig.make()
        let missing = FakeTool("lookup", outcome: .failure("There is no task with that id."))
        let loop = rig.loop(
            LoopScriptModel([callTurn("lookup", id: "a"), callTurn("lookup", id: "b"), answerTurn("never")]),
            tools: [missing]
        )
        let task = try await rig.task(budget: TaskBudget(maxSteps: 2))
        let done = try await loop.run(taskID: task.id)
        #expect(done.state == .failed)

        let entries = try await rig.stores.audit.entries(
            matching: AuditFilter(taskID: task.id),
            before: nil,
            limit: 50
        )
        let failedCall = try #require(entries.first { $0.action == .toolCall && $0.outcome == .error })
        #expect(failedCall.detail.values["error"] == .string("not_found"))
        let finished = try #require(entries.first { $0.action == .runFinished })
        #expect(finished.detail.values["reason"] == .string("step_limit"))
        // Content-free: the model-facing text is not in the audit.
        #expect(
            !entries.contains { $0.detail.values.values.contains(.string("There is no task with that id.")) }
        )
    }
}

// BUG-02/BUG-04: with nothing chosen, the default is the installed model, never "no model".
@Test func theDefaultModelFallsBackToWhatIsInstalled() {
    let pinned = DefaultModel.manifest.id
    #expect(DefaultModel.effectiveID(chosen: nil, installed: ["Other", pinned]) == pinned)
    #expect(DefaultModel.effectiveID(chosen: nil, installed: ["Other"]) == "Other")
    #expect(DefaultModel.effectiveID(chosen: "Mine", installed: ["Other"]) == "Mine")
    #expect(DefaultModel.effectiveID(chosen: nil, installed: []) == nil)
}

// BUG-10b: the model sees each argument's description; none may be missing (ask_user's wasn't there).
@Test func everyBuiltInArgumentHasADescription() throws {
    for spec in BuiltinTools.all {
        let schema = try #require(
            try JSONSerialization.jsonObject(with: Data(spec.parametersJSONSchema.utf8)) as? [String: Any]
        )
        let properties = schema["properties"] as? [String: [String: Any]] ?? [:]
        for (name, property) in properties {
            #expect(property["description"] as? String != nil, "\(spec.name).\(name) has no description")
        }
    }
}
