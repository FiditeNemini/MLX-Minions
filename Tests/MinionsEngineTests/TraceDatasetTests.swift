import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Testing

// SE-004 (D-102): the training dataset holds verified successes only, labelled from the
// improvement memory. A check decides (reviewed apply, the user's verdict), never a model.
@Suite struct TraceDatasetTests {
    private struct Rig {
        let stores: EngineStores
        let agent: AgentProfile

        init() async throws {
            stores = try MinionsStores.inMemory()
            agent = AgentProfile(name: "Coder", instructions: "Write careful code.")
            try await stores.agents.saveAgent(agent)
        }

        /// A task with a user request, one tool call and its result, and a final answer.
        func task(
            _ request: String = "Add a slug helper to utils.py",
            state: TaskState = .completed
        ) async throws -> TaskRecord {
            let task = try await stores.tasks.createTask(
                NewTask(agentID: agent.id, request: request, grants: [])
            )
            _ = try await stores.tasks.transition(taskID: task.id, to: .running)
            _ = try await stores.tasks.appendMessage(
                taskID: task.id,
                role: .user,
                content: request,
                toolCallID: nil
            )
            _ = try await stores.tasks.appendMessage(
                taskID: task.id,
                role: .assistant,
                content: "",
                toolCallID: nil,
                toolCalls: [ToolCall(id: "c1", name: "read_file", argumentsJSON: #"{"path":"utils.py"}"#)]
            )
            _ = try await stores.tasks.appendMessage(
                taskID: task.id,
                role: .tool,
                content: "def x(): pass",
                toolCallID: "c1"
            )
            _ = try await stores.tasks.appendMessage(
                taskID: task.id,
                role: .assistant,
                content: "Added slugify.",
                toolCallID: nil
            )
            switch state {
            case .completed:
                return try await stores.tasks.transition(
                    taskID: task.id,
                    to: .completed,
                    failureReason: nil,
                    finalAnswer: "Added slugify."
                )
            case .failed:
                return try await stores.tasks.transition(
                    taskID: task.id,
                    to: .failed,
                    failureReason: "budget: step limit reached",
                    finalAnswer: nil
                )
            default:
                return task
            }
        }

        func applied(_ task: TaskRecord, files: Int64) async throws {
            try await stores.audit.append(
                AuditDraft(
                    actor: .user,
                    action: .changesApplied,
                    taskID: task.id,
                    detail: try AuditDetail(["files": .int(files), "phase": .string("started")])
                )
            )
            try await stores.audit.append(
                AuditDraft(
                    actor: .user,
                    action: .changesApplied,
                    taskID: task.id,
                    detail: try AuditDetail([
                        "files": .int(files), "applied": .int(files), "phase": .string("finished"),
                    ])
                )
            )
        }

        func denied(_ task: TaskRecord, _ detail: [String: AuditValue]) async throws {
            try await stores.audit.append(
                AuditDraft(
                    actor: .agent(id: agent.id, name: agent.name),
                    action: .toolCall,
                    outcome: .denied,
                    taskID: task.id,
                    detail: try AuditDetail(detail)
                )
            )
        }
    }

    private func outcome(_ report: TraceReport, _ task: TaskRecord) -> TraceExclusion?? {
        report.tasks.first { $0.task.id == task.id }.map(\.exclusion)
    }

    @Test func appliedChangesMakeAVerifiedChatTrace() async throws {
        let rig = try await Rig()
        let task = try await rig.task()
        try await rig.applied(task, files: 2)
        let report = try await TraceDataset.build(stores: rig.stores)
        let record = try #require(report.records.first)
        #expect(report.records.count == 1)
        #expect(record.labels.checks == [.changesApplied] && record.labels.appliedFiles == 2)
        #expect(record.messages.map(\.role) == ["system", "user", "assistant", "tool", "assistant"])
        #expect(record.messages[0].content.hasPrefix("Write careful code."))
        #expect(record.messages[2].toolCalls?.first?.function.name == "read_file")
        #expect(record.messages[3].toolCallID == "c1")
        #expect(record.meta.agent == "Coder" && record.meta.taskID == task.id)
        let line = try record.line()
        #expect(
            line.contains(
                #""tool_calls":[{"function":{"arguments":"{\"path\":\"utils.py\"}","name":"read_file"}"#
            )
        )
        #expect(line.contains(#""tool_call_id":"c1""#) && line.contains(#""schema":"minions.trace.v1""#))
    }

    @Test func onlyACheckVerifiesAndTheUsersRejectionWins() async throws {
        let rig = try await Rig()
        let unverified = try await rig.task("Summarise the notes")
        let kept = try await rig.task("Write a haiku about rain")
        let rejected = try await rig.task("Rename the module")
        let failed = try await rig.task("Fix the build", state: .failed)
        try await rig.applied(rejected, files: 1)
        try await TraceDataset.setVerdict(taskID: kept.id, .kept, stores: rig.stores)
        try await TraceDataset.setVerdict(taskID: rejected.id, .rejected, stores: rig.stores)
        let report = try await TraceDataset.build(stores: rig.stores)
        #expect(report.records.map(\.meta.taskID) == [kept.id])
        #expect(report.records.first?.labels.checks == [.userKept])
        #expect(outcome(report, unverified) == .some(.unverified))
        #expect(outcome(report, rejected) == .some(.userRejected))
        #expect(outcome(report, failed) == .some(.notCompleted))
        #expect(report.excluded == [.unverified: 1, .userRejected: 1, .notCompleted: 1])
    }

    @Test func highRiskIsLeftOutAndRecoveredProblemsBecomeLabels() async throws {
        let rig = try await Rig()
        let risky = try await rig.task("Tidy the repo")
        try await rig.denied(risky, ["tool": .string("run_command"), "refusal": .string("not_granted")])
        let recovered = try await rig.task("Tidy the docs")
        try await rig.denied(recovered, ["refusal": .string("malformed_call"), "count": .int(2)])
        for task in [risky, recovered] {
            try await TraceDataset.setVerdict(taskID: task.id, .kept, stores: rig.stores)
        }
        let report = try await TraceDataset.build(stores: rig.stores)
        #expect(outcome(report, risky) == .some(.highRiskFlag))
        #expect(report.records.map(\.meta.taskID) == [recovered.id])
        #expect(report.records.first?.labels.problems == ["malformed_tool_call": 2])
    }

    // D-104: a page's refused ads and trackers are not the agent's problem; its own address is.
    @Test func refusedPageContentIsNotCountedAsAProblem() async throws {
        let rig = try await Rig()
        let task = try await rig.task("Snap stuff.co.nz")
        try await rig.stores.audit.append(
            AuditDraft(
                actor: .agent(id: rig.agent.id, name: rig.agent.name),
                action: .webRequest,
                taskID: task.id,
                detail: try AuditDetail([
                    "tool": .string("web_screenshot"), "url": .string("https://stuff.co.nz"),
                ])
            )
        )
        for host in ["bidder.teads.tv", "ads.example", "www.stuff.co.nz"] {
            try await rig.stores.audit.append(
                AuditDraft(
                    actor: .system,
                    action: .webRequest,
                    outcome: .denied,
                    taskID: task.id,
                    detail: try AuditDetail(["via": .string("proxy"), "host": .string(host)])
                )
            )
        }
        let audit = try await SafetyMonitor(stores: rig.stores).audit(taskID: task.id)
        let found = ProblemMiner.mine(agentID: rig.agent.id, tasks: [task], audit: audit)
        #expect(found.map(\.kind) == [.webRefused] && found.first?.count == 1)
    }

    @Test func benchmarkPromptsAreNeverTrainedOn() async throws {
        let rig = try await Rig()
        let prompt = try #require(BenchCase.all.first { $0.prompt.count > 100 }).prompt
        let copied = try await rig.task("Please do this:\n" + prompt.uppercased())
        try await TraceDataset.setVerdict(taskID: copied.id, .kept, stores: rig.stores)
        let report = try await TraceDataset.build(stores: rig.stores)
        #expect(report.records.isEmpty && outcome(report, copied) == .some(.benchmarkPrompt))
        // A short benchmark prompt counts only as the whole request.
        let short = "What is 17 multiplied by 23? Reply with the number only."
        #expect(TraceDataset.isBenchmark("  what is 17 multiplied by 23?   reply with the number only. "))
        #expect(!TraceDataset.isBenchmark("Explain how you would answer: " + short))
    }

    @Test func proposalsThatCiteATaskLabelItWithTheirCause() async throws {
        let rig = try await Rig()
        let task = try await rig.task()
        try await rig.applied(task, files: 1)
        try await rig.stores.memory.addProposal(
            ImproverProposal(
                agentID: rig.agent.id,
                cause: "Reads files before editing them",
                change: "Say so",
                instructions: "Write careful code. Read first.",
                taskID: nil,
                proposer: "Improver",
                evidence: [task.id]
            )
        )
        let record = try #require(try await TraceDataset.build(stores: rig.stores).records.first)
        #expect(
            record.labels.causes == [
                TraceCause(text: "Reads files before editing them", status: "pending", via: "proposal")
            ]
        )
    }

    @Test func theFileIsNewOwnerOnlyAndTheExportIsAudited() async throws {
        let rig = try await Rig()
        let task = try await rig.task()
        try await TraceDataset.setVerdict(taskID: task.id, .kept, stores: rig.stores)
        let report = try await TraceDataset.build(stores: rig.stores)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "traces-\(UUID().uuidString).jsonl"
        )
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try await TraceDataset.write(report, to: url, audit: rig.stores.audit) == 1)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try String(contentsOf: url, encoding: .utf8).split(separator: "\n").count == 1)
        await #expect(throws: AuditError.self) {
            try await TraceDataset.write(report, to: url, audit: rig.stores.audit)
        }
        let entries = try await rig.stores.audit.entries(matching: AuditFilter(), before: nil, limit: 50)
        #expect(entries.contains { $0.action == .tracesExported })
        #expect(entries.contains { $0.action == .traceVerdict && $0.taskID == task.id })
    }

    @Test func oneTasksStatusFollowsItsVerdict() async throws {
        let rig = try await Rig()
        let task = try await rig.task()
        #expect(try await TraceDataset.status(taskID: task.id, stores: rig.stores)?.exclusion == .unverified)
        try await TraceDataset.setVerdict(taskID: task.id, .kept, stores: rig.stores)
        let kept = try #require(try await TraceDataset.status(taskID: task.id, stores: rig.stores))
        #expect(kept.verdict == .kept && kept.exclusion == nil && kept.checks == [.userKept])
        try await TraceDataset.setVerdict(taskID: task.id, .rejected, stores: rig.stores)
        #expect(
            try await TraceDataset.status(taskID: task.id, stores: rig.stores)?.exclusion == .userRejected
        )
        let running = try await rig.task(state: .running)
        #expect(try await TraceDataset.status(taskID: running.id, stores: rig.stores) == nil)
    }

    @Test func onlyAFinishedTaskCanBeMarked() async throws {
        let rig = try await Rig()
        let failed = try await rig.task(state: .failed)
        await #expect(throws: TaskStoreError.self) {
            try await TraceDataset.setVerdict(taskID: failed.id, .kept, stores: rig.stores)
        }
        try await TraceDataset.setVerdict(taskID: failed.id, .rejected, stores: rig.stores)
        let running = try await rig.task(state: .running)
        await #expect(throws: TaskStoreError.self) {
            try await TraceDataset.setVerdict(taskID: running.id, .kept, stores: rig.stores)
        }
        await #expect(throws: TaskStoreError.self) {
            try await TraceDataset.setVerdict(taskID: UUID(), .kept, stores: rig.stores)
        }
    }
}
