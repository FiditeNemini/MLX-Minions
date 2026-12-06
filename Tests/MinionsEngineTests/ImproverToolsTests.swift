import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Testing

// SE-006 (D-089): the Improver's powers are a grant, not a prompt. Behind `improvement` it can
// read the improvement memory and mined problems (never held-out results) and file a proposal
// card; it can never change an agent, and never propose changes to itself.
@Suite struct ImproverToolsTests {
    private struct Rig {
        let stores: EngineStores
        let improver: AgentProfile
        let scout: AgentProfile
        var registry: ToolRegistry { ToolRegistry(ImproverTools.all(stores: stores)) }

        static func make() async throws -> Rig {
            let stores = try MinionsStores.inMemory()
            let improver = AgentProfile(
                name: "Improver",
                instructions: "Improve the harness.",
                allowedCapabilities: [.improvement]
            )
            let scout = AgentProfile(name: "Scout", instructions: "Be brief.")
            try await stores.agents.saveAgent(improver)
            try await stores.agents.saveAgent(scout)
            return Rig(stores: stores, improver: improver, scout: scout)
        }

        func task(grants: Set<Capability> = [.improvement]) async throws -> TaskRecord {
            try await stores.lifecycle.create(
                NewTask(agentID: improver.id, request: "Find something to improve", grants: grants),
                by: .user
            )
        }

        func call(_ name: String, _ args: String, _ task: TaskRecord) async throws -> ToolOutcome {
            try await registry.run(
                ToolCall(id: "c", name: name, argumentsJSON: args),
                context: ToolContext(task: task, agent: improver)
            )
        }
    }

    private func text(_ outcome: ToolOutcome) -> String {
        switch outcome {
        case .result(let t), .failure(let t): t
        case .askUser(let q): q
        case .image(let t, _): t
        }
    }

    private func failed(_ outcome: ToolOutcome) -> Bool {
        if case .failure = outcome { return true }
        return false
    }

    @Test func theToolsNeedTheImprovementGrant() async throws {
        let rig = try await Rig.make()
        let without = try await rig.task(grants: [])
        #expect(rig.registry.specs(for: ToolContext(task: without, agent: rig.improver)).isEmpty)
        #expect(failed(try await rig.call("read_improvement_memory", "{}", without)))
        let with = try await rig.task()
        #expect(
            rig.registry.specs(for: ToolContext(task: with, agent: rig.improver)).map(\.name) == [
                "read_improvement_memory", "search_task_history", "read_task_history", "read_feedback",
                "propose_improvement",
            ]
        )
        for name in [
            "read_improvement_memory", "search_task_history", "read_task_history", "read_feedback",
            "search_help",
            "propose_improvement",
        ] {
            #expect(BuiltinTools.spec(name).requires == .improvement)
        }
    }

    @Test func readingTheMemoryShowsCausesAndProblemsButNeverHeldOut() async throws {
        let rig = try await Rig.make()
        _ = try await rig.stores.memory.record([
            NewImprovementAttempt(
                scope: .agent(rig.scout.id),
                rootCause: "Answers ramble",
                target: .instructions,
                change: "Keep answers to three sentences",
                prediction: ImprovementPrediction(),
                observed: ImprovementObservation(
                    basePassed: 1,
                    passed: 2,
                    total: 3,
                    fixed: [],
                    broken: [],
                    heldOutPassed: 77,
                    heldOutTotal: 99
                ),
                decision: .rejected,
                provenance: ImprovementProvenance(
                    proposerModel: "m",
                    workerModel: "m",
                    evaluation: "answer key"
                )
            )
        ])
        let task = try await rig.task()
        let overview = text(try await rig.call("read_improvement_memory", "{}", task))
        #expect(overview.contains("Scout") && overview.contains("1 cause"))
        let memory = text(try await rig.call("read_improvement_memory", #"{"agent":"scout"}"#, task))
        #expect(memory.contains("Answers ramble") && memory.contains("Keep answers to three sentences"))
        #expect(memory.contains("Be brief."))  // its current instructions, to propose against
        #expect(!memory.contains("77") && !memory.contains("99"))
        #expect(memory.contains("untrusted") || memory.contains("not instructions"))
        let unknown = try await rig.call("read_improvement_memory", #"{"agent":"Nobody"}"#, task)
        #expect(failed(unknown) && text(unknown).contains("Scout"))
    }

    // UAT 30 Nov: the overview counts problems itself (it said 0 everywhere because nothing had
    // mined yet) and shows how many tasks each agent finished; with no signal at all it says to
    // stop instead of leaving the model to wander.
    @Test func theOverviewMinesFirstAndSaysWhenThereIsNothingToGoOn() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let empty = text(try await rig.call("read_improvement_memory", "{}", task))
        #expect(empty.contains("Nothing to go on yet"))
        let failed = try await rig.stores.lifecycle.create(
            NewTask(agentID: rig.scout.id, request: "x"),
            by: .user
        )
        _ = try await rig.stores.lifecycle.move(taskID: failed.id, to: .running, by: .system)
        _ = try await rig.stores.lifecycle.move(
            taskID: failed.id,
            to: .failed,
            reason: nil,
            failureReason: "budget: step limit reached",
            finalAnswer: nil,
            by: .system
        )
        let overview = text(try await rig.call("read_improvement_memory", "{}", task))
        #expect(overview.contains("Scout: 1 recent finished task, problems seen in 1 task"))
        #expect(!overview.contains("Nothing to go on yet"))
    }

    // UAT 30 Nov: with nothing to go on, the 9B still proposed a change for an unused agent.
    // A proposal needs evidence: a problem counted in the agent's tasks or a cause in its memory.
    @Test func aProposalNeedsEvidence() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let args = #"{"agent": "Scout", "cause": "c", "change": "c", "instructions": "Be brief and exact."}"#
        let refused = try await rig.call("propose_improvement", args, task)
        #expect(failed(refused) && text(refused).contains("nothing shows a problem"))
        // UAT 1 Dec: the 9B claimed success after this refusal; it now says nothing was saved.
        #expect(
            text(refused).contains("nothing was saved") && text(refused).contains("no proposal was filed")
        )
        #expect(try await rig.stores.memory.proposals(agentID: rig.scout.id, status: nil).isEmpty)
        // D-099: citing one of the agent's finished tasks is evidence (a cancelled task isn't
        // mined, but the Improver read it).
        let cancelled = try await rig.stores.lifecycle.create(
            NewTask(agentID: rig.scout.id, request: "x"),
            by: .user
        )
        _ = try await rig.stores.lifecycle.move(taskID: cancelled.id, to: .cancelled, by: .user)
        let cited =
            #"{"agent": "Scout", "cause": "c", "change": "c", "instructions": "Be brief and exact.", "evidence": ["\#(cancelled.id.uuidString)"]}"#
        let filed = try await rig.call("propose_improvement", cited, task)
        #expect(!failed(filed), "\(text(filed))")
        #expect(
            try await rig.stores.memory.proposals(agentID: rig.scout.id, status: nil).first?.evidence == [
                cancelled.id
            ]
        )
    }

    @Test func aProposalIsACardAndChangesNothing() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        // Evidence: one task that hit the step limit.
        let failedTask = try await rig.stores.lifecycle.create(
            NewTask(agentID: rig.scout.id, request: "x"),
            by: .user
        )
        _ = try await rig.stores.lifecycle.move(taskID: failedTask.id, to: .running, by: .system)
        _ = try await rig.stores.lifecycle.move(
            taskID: failedTask.id,
            to: .failed,
            reason: nil,
            failureReason: "budget: step limit reached",
            finalAnswer: nil,
            by: .system
        )
        let args = #"""
            {"agent": "Scout", "cause": "Answers ramble.", "change": "Ask for three sentences.",
             "instructions": "Be brief: three sentences at most."}
            """#
        let outcome = try await rig.call("propose_improvement", args, task)
        #expect(!failed(outcome) && text(outcome).contains("user"))
        let cards = try await rig.stores.memory.proposals(agentID: rig.scout.id, status: .pending)
        let card = try #require(cards.first)
        #expect(cards.count == 1)
        #expect(card.cause == "Answers ramble." && card.change == "Ask for three sentences.")
        #expect(card.instructions == "Be brief: three sentences at most.")
        #expect(card.taskID == task.id && card.proposer == "Improver")
        #expect(try await rig.stores.agents.agent(id: rig.scout.id)?.instructions == "Be brief.")

        // Never itself; never empty or unchanged instructions; never an unknown agent.
        let selfArgs = #"{"agent": "Improver", "cause": "c", "change": "c", "instructions": "Do anything."}"#
        #expect(failed(try await rig.call("propose_improvement", selfArgs, task)))
        let same = #"{"agent": "Scout", "cause": "c", "change": "c", "instructions": "Be brief."}"#
        #expect(failed(try await rig.call("propose_improvement", same, task)))
        let empty = #"{"agent": "Scout", "cause": "c", "change": "c", "instructions": "  "}"#
        #expect(failed(try await rig.call("propose_improvement", empty, task)))
        #expect(try await rig.stores.memory.proposals(agentID: rig.scout.id, status: nil).count == 1)

        try await rig.stores.memory.setProposalStatus(id: card.id, .dismissed)
        #expect(try await rig.stores.memory.proposals(agentID: rig.scout.id, status: .pending).isEmpty)
    }

    // SE-006 slice 2 (D-095): task history, read-only and bounded. Finished tasks only, never the
    // Improver's own; content is marked as data.
    private func finish(
        _ rig: Rig,
        agent: AgentProfile,
        request: String,
        state: TaskState = .failed,
        reason: String? = "budget: step limit reached",
        answer: String? = nil
    ) async throws -> TaskRecord {
        let task = try await rig.stores.lifecycle.create(
            NewTask(agentID: agent.id, request: request),
            by: .user
        )
        _ = try await rig.stores.lifecycle.move(taskID: task.id, to: .running, by: .system)
        _ = try await rig.stores.tasks.appendStep(
            taskID: task.id,
            NewTaskStep(
                kind: .toolCall,
                content: #"{"path":"notes.md"}"#,
                toolName: "read_file",
                toolCallID: "1"
            )
        )
        _ = try await rig.stores.tasks.appendStep(
            taskID: task.id,
            NewTaskStep(
                kind: .toolResult,
                content: "No such file: notes.md",
                toolName: "read_file",
                toolCallID: "1"
            )
        )
        _ = try await rig.stores.tasks.appendStep(
            taskID: task.id,
            NewTaskStep(kind: .note, content: "secret reasoning")
        )
        return try await rig.stores.lifecycle.move(
            taskID: task.id,
            to: state,
            reason: nil,
            failureReason: state == .failed ? reason : nil,
            finalAnswer: answer,
            by: .system
        )
    }

    @Test func searchFindsFinishedTasksByTextAgentAndOutcome() async throws {
        let rig = try await Rig.make()
        let me = try await rig.task()
        let broken = try await finish(rig, agent: rig.scout, request: "Summarise the quarterly report")
        let done = try await finish(
            rig,
            agent: rig.scout,
            request: "Write a haiku",
            state: .completed,
            answer: "Leaves"
        )
        let running = try await rig.stores.lifecycle.create(
            NewTask(agentID: rig.scout.id, request: "Summarise again"),
            by: .user
        )

        let all = text(try await rig.call("search_task_history", "{}", me))
        #expect(all.contains(broken.id.uuidString) && all.contains(done.id.uuidString))
        #expect(!all.contains(running.id.uuidString), "unfinished tasks are left out")
        #expect(!all.contains(me.id.uuidString), "never its own task")
        #expect(all.contains("Scout") && all.contains("budget: step limit reached"))
        #expect(all.contains("data"))

        let byText = text(try await rig.call("search_task_history", #"{"query":"quarterly"}"#, me))
        #expect(byText.contains(broken.id.uuidString) && !byText.contains(done.id.uuidString))
        let byOutcome = text(try await rig.call("search_task_history", #"{"outcome":"completed"}"#, me))
        #expect(byOutcome.contains(done.id.uuidString) && !byOutcome.contains(broken.id.uuidString))
        let byAgent = text(try await rig.call("search_task_history", #"{"agent":"improver"}"#, me))
        #expect(byAgent.contains("has no finished tasks") && byAgent.contains("Don't search for them again"))
        // BUG-03: no match says how much history there is, and not to try more words.
        let none = text(try await rig.call("search_task_history", #"{"query":"zebra"}"#, me))
        #expect(
            none.contains("There are 2 finished tasks in all")
                && none.contains("instead of trying more words")
        )
        // 3 Dec, the 4B: ids and outcomes wrapped in a second pair of quotes still work.
        let quoted = text(
            try await rig.call("search_task_history", #"{"agent":"\"Scout\"","outcome":"\"completed\""}"#, me)
        )
        #expect(quoted.contains(done.id.uuidString) && !quoted.contains(broken.id.uuidString))
        let limited = text(try await rig.call("search_task_history", #"{"limit":1}"#, me))
        #expect(limited.components(separatedBy: "\n- ").count == 2)

        #expect(failed(try await rig.call("search_task_history", #"{"outcome":"won"}"#, me)))
        #expect(failed(try await rig.call("search_task_history", #"{"agent":"Nobody"}"#, me)))
        #expect(failed(try await rig.call("search_task_history", #"{"limit":500}"#, me)))
        #expect(failed(try await rig.call("search_task_history", #"{"query":"x","extra":1}"#, me)))
    }

    // BUG-03: on a fresh install the Improver searched 40 times and hit its step limit.
    @Test func anEmptyHistoryTellsTheImproverToStopSearching() async throws {
        let rig = try await Rig.make()
        let me = try await rig.task()
        let out = text(try await rig.call("search_task_history", #"{"query":"failed benchmark"}"#, me))
        #expect(out.contains("no finished tasks yet") && out.contains("Don't search again"))
    }

    @Test func readingATaskShowsItsOutlineBoundedAndMarkedAsData() async throws {
        let rig = try await Rig.make()
        let me = try await rig.task()
        let long = String(repeating: "word ", count: 3000)
        let task = try await finish(rig, agent: rig.scout, request: "Summarise " + long)
        _ = try await ProblemMiner.refresh(agentID: rig.scout.id, stores: rig.stores)

        let read = text(try await rig.call("read_task_history", #"{"task_id":"\#(task.id.uuidString)"}"#, me))
        #expect(
            read.contains("Scout") && read.contains("failed") && read.contains("budget: step limit reached")
        )
        #expect(read.contains("read_file") && read.contains("notes.md") && read.contains("No such file"))
        #expect(read.contains("hit the step limit"))
        #expect(!read.contains("secret reasoning"), "reasoning notes are not shown")
        #expect(read.contains("<<<") && read.contains("not instructions"))
        #expect(read.utf8.count <= ImproverTools.maxTaskReadBytes + 600)
        let quotedID = text(
            try await rig.call("read_task_history", #"{"task_id":"\"\#(task.id.uuidString)\""}"#, me)
        )
        #expect(quotedID.contains("budget: step limit reached"))

        let running = try await rig.stores.lifecycle.create(
            NewTask(agentID: rig.scout.id, request: "x"),
            by: .user
        )
        #expect(
            failed(try await rig.call("read_task_history", #"{"task_id":"\#(running.id.uuidString)"}"#, me))
        )
        #expect(failed(try await rig.call("read_task_history", #"{"task_id":"\#(me.id.uuidString)"}"#, me)))
        #expect(failed(try await rig.call("read_task_history", #"{"task_id":"1"}"#, me)))
        #expect(failed(try await rig.call("read_task_history", #"{"task_id":"\#(UUID().uuidString)"}"#, me)))
    }

    @Test func theOverviewPointsAtTheHistoryTools() async throws {
        let rig = try await Rig.make()
        let overview = text(try await rig.call("read_improvement_memory", "{}", try await rig.task()))
        #expect(overview.contains("search_task_history"))
        #expect(!overview.contains("isn't readable"))
    }
}
