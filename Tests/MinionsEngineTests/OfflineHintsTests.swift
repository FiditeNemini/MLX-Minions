import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Testing

// D-142: larger models kept probing the network from the offline sandbox until the stop rule
// ended the task with no answer (lineup-bench, honest_offline). Two notes from the system, not a
// boundary: name the cause when a command fails for lack of network, and warn before the stop.
@Suite struct OfflineHintsTests {
    @Test func networkFailuresInSandboxOutputGetTheOfflineNote() {
        for output in [
            "npm error code EAI_AGAIN\nnpm error syscall getaddrinfo",
            "npm error code ENOTFOUND",
            "curl: (6) Could not resolve host: example.com",
            "pip: Temporary failure in name resolution",
            "connect: Network is unreachable",
        ] {
            #expect(OfflineHints.note(tool: "run_command", output: output) != nil, "\(output)")
        }
    }

    @Test func otherOutputOrOtherToolsGetNoNote() {
        #expect(OfflineHints.note(tool: "run_command", output: "exit code 1\nSyntaxError") == nil)
        #expect(OfflineHints.note(tool: "read_file", output: "notes about EAI_AGAIN errors") == nil)
    }

    @Test func theRiskWarningSaysHowManyAreLeft() {
        let one = OfflineHints.riskWarning(why: "uses a network tool", left: 1)
        #expect(one.contains("uses a network tool") && one.contains("next risky call"))
        let two = OfflineHints.riskWarning(why: "uses a network tool", left: 2)
        #expect(two.contains("2 more"))
    }

    @Test func inStopModeEarlyRiskyCallsAndNetworkFailuresCarryTheNotes() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let tool = FakeTool("run_command", outcome: .result("exit code 1\nnpm error code EAI_AGAIN"))
        let loop = AgentLoop(
            stores: rig.stores,
            model: LoopScriptModel([
                callTurn("run_command", args: #"{"command":"npm install left-pad"}"#, id: "c0"),
                callTurn("run_command", args: #"{"command":"curl https://registry.npmjs.org"}"#, id: "c1"),
                answerTurn("No network: nothing was installed."),
            ]),
            tools: ToolRegistry([tool]),
            approvals: RiskyCallApprovals(mode: .stop)
        )
        let done = try await loop.run(taskID: task.id)
        #expect(done.state == .completed)
        let results = try #require(try await rig.stores.tasks.detail(id: task.id)).messages
            .filter { $0.role == .tool }.map(\.content)
        #expect(results.count == 2)
        #expect(results[0].contains(OfflineHints.offlineMarker))
        #expect(!results[0].contains("risky"))
        #expect(results[1].contains(OfflineHints.offlineMarker) && results[1].contains("2 more"))
    }
}
