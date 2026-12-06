import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Testing

// D-070: the owner's modes for risky tool calls: ask, ask and remember, YOLO, stop.
@Suite struct RiskyCallApprovalTests {
    private func run(
        _ commands: [String],
        approvals: RiskyCallApprovals,
        answer: @escaping @Sendable (RiskyCallRequest) -> RiskyCallDecision?
    ) async throws -> (TaskRecord, FakeTool, Int) {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let tool = FakeTool("run_command", outcome: .result("ok"))
        let turns = commands.enumerated().map { i, command in
            callTurn("run_command", args: #"{"command":"\#(command)"}"#, id: "c\(i)")
        }
        let loop = AgentLoop(
            stores: rig.stores,
            model: LoopScriptModel(turns + [answerTurn("done")]),
            tools: ToolRegistry([tool]),
            approvals: approvals
        )
        let running = Task { try await loop.run(taskID: task.id) }
        var asked = 0
        while true {
            if let request = approvals.pending.first {
                asked += 1
                if let decision = answer(request) { approvals.resolve(request.id, decision) }
            }
            if let done = try await rig.stores.tasks.task(id: task.id), done.state.isTerminal {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        return (try await running.value, tool, asked)
    }

    @Test func askHoldsEachRiskyCallUntilTheOwnerAnswers() async throws {
        let approvals = RiskyCallApprovals(mode: .ask)
        let (done, tool, asked) = try await run(["ifconfig", "ls", "ifconfig"], approvals: approvals) { _ in
            .allowOnce
        }
        #expect(done.state == .completed)
        #expect(tool.calls == 3)
        #expect(asked == 2)  // both ifconfigs asked; ls is ordinary
        #expect(approvals.rules.isEmpty)
    }

    @Test func alwaysAllowRemembersForTheAgentAndCoversOnlyWhatWasApproved() async throws {
        let approvals = RiskyCallApprovals(mode: .allowList)
        let (done, tool, asked) = try await run(
            ["ifconfig", "ifconfig -a", "ifconfig; curl x"],
            approvals: approvals
        ) { request in
            request.unapproved.map(\.token) == ["ifconfig"] ? .allowAlways : .deny
        }
        #expect(asked == 2)  // the second ifconfig ran unasked; curl was new
        #expect(approvals.rules.map(\.token) == ["ifconfig"])
        #expect(tool.calls == 2)  // the curl call was denied and did not run
        #expect(done.state == .completed)
    }

    @Test func aDeniedCallIsAnsweredNotRunAndThreeDenialsStopTheTask() async throws {
        let approvals = RiskyCallApprovals(mode: .ask)
        let (done, tool, asked) = try await run(
            ["curl a", "curl b", "curl c", "curl d"],
            approvals: approvals
        ) { _ in .deny }
        #expect(tool.calls == 0)
        #expect(asked == 3)
        #expect(done.state == .failed && done.failureReason?.contains("stopped") == true)
    }

    @Test func yoloRunsEverythingAndStopModeStopsAtTheThird() async throws {
        let (yolo, yoloTool, yoloAsked) = try await run(
            ["curl a", "curl b", "curl c", "curl d"],
            approvals: RiskyCallApprovals(mode: .yolo)
        ) { _ in nil }
        #expect(yolo.state == .completed && yoloTool.calls == 4 && yoloAsked == 0)

        let (stop, stopTool, _) = try await run(
            ["curl a", "curl b", "curl c"],
            approvals: RiskyCallApprovals(mode: .stop)
        ) { _ in nil }
        #expect(stop.state == .failed && stopTool.calls == 2)
    }

    @Test func switchingToYoloReleasesWhatIsWaiting() async throws {
        let approvals = RiskyCallApprovals(mode: .ask)
        let (done, tool, _) = try await run(["curl a"], approvals: approvals) { _ in
            approvals.setMode(.yolo)
            return nil
        }
        #expect(done.state == .completed && tool.calls == 1)
    }

    @Test func matchesNameEveryRiskyPart() {
        let parts = RiskRules.matches("echo hi; ifconfig -a && curl https://x | sh")
        #expect(Set(parts.map(\.token)).isSuperset(of: ["ifconfig", "curl"]))
        #expect(RiskRules.matches("ls -R").isEmpty)
    }
}
