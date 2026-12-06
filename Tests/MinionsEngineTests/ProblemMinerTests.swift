import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Testing

// SE-002 (D-087): problems mined from an agent's real tasks and the audit trail, as content-free
// evidence for the improvement memory. Labels and counts only: never a request, answer or argument.
@Suite struct ProblemMinerTests {
    private let agent = UUID()

    private func task(_ state: TaskState, _ reason: String? = nil, agent: UUID? = nil) -> TaskRecord {
        var t = TaskRecord(
            id: UUID(),
            agentID: agent ?? self.agent,
            request: "secret request text",
            grants: [],
            createdAt: Date(),
            updatedAt: Date()
        )
        t.state = state
        t.failureReason = reason
        return t
    }

    private func denied(
        _ task: TaskRecord,
        _ action: AuditAction,
        _ detail: [String: AuditValue],
        in stores: EngineStores
    ) async throws {
        try await stores.audit.append(
            AuditDraft(
                actor: .agent(id: agent, name: "Scout"),
                action: action,
                outcome: .denied,
                taskID: task.id,
                detail: try AuditDetail(detail)
            )
        )
    }

    @Test func failuresAndRefusalsBecomeLabelledEvidence() async throws {
        let stores = try MinionsStores.inMemory()
        let steps = task(.failed, "budget: step limit reached")
        let tokens = task(.failed, "budget: token limit reached")
        let unreadable = task(.failed, "the model's tool calls could not be read: no tool call could be read")
        let empty = task(.failed, "the model returned nothing")
        let other = task(.failed, "could not start: the model is not installed")
        let fine = task(.completed)
        let running = task(.running, nil)
        let elsewhere = task(.failed, "budget: step limit reached", agent: UUID())
        try await denied(
            fine,
            .toolCall,
            ["tool": .string("run_command"), "refusal": .string("not_granted")],
            in: stores
        )
        try await denied(
            fine,
            .toolCall,
            ["tool": .string("run_command"), "refusal": .string("not_granted")],
            in: stores
        )
        try await denied(
            fine,
            .toolCall,
            ["refusal": .string("malformed_call"), "count": .int(3)],
            in: stores
        )
        try await denied(
            fine,
            .webRequest,
            ["tool": .string("web_fetch"), "reason": .string("private_address")],
            in: stores
        )
        try await denied(elsewhere, .toolCall, ["refusal": .string("unknown_tool")], in: stores)
        let audit = try await stores.audit.entries(
            matching: AuditFilter(outcome: .denied),
            before: nil,
            limit: 100
        )

        let found = ProblemMiner.mine(
            agentID: agent,
            tasks: [steps, tokens, unreadable, empty, other, fine, running, elsewhere],
            audit: audit,
            at: Date(timeIntervalSince1970: 1000)
        )
        func count(_ kind: ProblemKind, _ task: TaskRecord) -> Int? {
            found.first { $0.kind == kind && $0.taskID == task.id }?.count
        }
        #expect(count(.stepLimit, steps) == 1)
        #expect(count(.tokenLimit, tokens) == 1)
        #expect(count(.unreadableToolCalls, unreadable) == 1)
        #expect(count(.emptyReply, empty) == 1)
        #expect(count(.otherFailure, other) == 1)
        #expect(count(.toolNotGranted, fine) == 2)
        #expect(count(.malformedToolCall, fine) == 3)
        #expect(count(.webRefused, fine) == 1)
        #expect(found.allSatisfy { $0.scope == .agent(agent) && $0.taskID != elsewhere.id })
        #expect(found.allSatisfy { $0.taskID != running.id })
        #expect(found.count == 8)
    }

    @Test func theDigestIsBoundedCountsWithoutContent() {
        let tasks = (0..<3).map { _ in UUID() }
        let evidence =
            tasks.map {
                ImprovementEvidence(
                    scope: .agent(agent),
                    kind: .stepLimit,
                    taskID: $0,
                    count: 1,
                    observedAt: Date()
                )
            } + [
                ImprovementEvidence(
                    scope: .agent(agent),
                    kind: .toolNotGranted,
                    taskID: tasks[0],
                    count: 4,
                    observedAt: Date()
                )
            ]
        let digest = ProblemMiner.digest(evidence, tasksSeen: 20)
        #expect(digest.contains("20 tasks"))
        #expect(digest.contains("3 tasks hit the step limit"))
        #expect(digest.contains("1 task") && digest.contains("not granted") && digest.contains("4 times"))
        #expect(!digest.contains("secret"))
        #expect(ProblemMiner.digest([], tasksSeen: 5).isEmpty)
        #expect(digest.utf8.count <= ProblemMiner.maxDigestBytes)
    }

    @Test func refreshMinesTheAgentsLatestTasksAndStoresTheEvidence() async throws {
        let stores = try MinionsStores.inMemory()
        let profile = AgentProfile(name: "Scout", instructions: "Be brief.")
        try await stores.agents.saveAgent(profile)
        #expect(try await ProblemMiner.refresh(agentID: profile.id, stores: stores).isEmpty)
        for reason in [
            "budget: step limit reached", "budget: step limit reached", "the model returned nothing",
        ] {
            let task = try await stores.lifecycle.create(
                NewTask(agentID: profile.id, request: "private words"),
                by: .user
            )
            _ = try await stores.lifecycle.move(taskID: task.id, to: .running, by: .system)
            _ = try await stores.lifecycle.move(
                taskID: task.id,
                to: .failed,
                reason: nil,
                failureReason: reason,
                finalAnswer: nil,
                by: .system
            )
        }
        let digest = try await ProblemMiner.refresh(agentID: profile.id, stores: stores)
        #expect(digest.contains("last 3 tasks") && digest.contains("2 tasks hit the step limit"))
        #expect(!digest.contains("private words"))
        let stored = try await stores.memory.evidence(scope: .agent(profile.id), limit: 10)
        #expect(stored.count == 3)
        // Mining again adds nothing new.
        _ = try await ProblemMiner.refresh(agentID: profile.id, stores: stores)
        #expect(try await stores.memory.evidence(scope: .agent(profile.id), limit: 10).count == 3)
    }
}
