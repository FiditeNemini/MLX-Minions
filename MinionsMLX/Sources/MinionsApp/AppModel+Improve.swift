import Foundation
import MinionsCore
import MinionsEngine
import MinionsPresentation

/// self-improve (D-043): the generator / verifier / coach loop, level 2 (one candidate) or a
/// capped level 3 (up to 10 rounds). The user accepts or rejects; nothing applies itself.
extension AppModel {
    /// The verifier's and coach's instructions: the team's agents of those names when the user
    /// has them (so they can be edited), else the defaults. Run on the improved agent's model, with
    /// the agent's skills after its instructions, as in its tasks.
    func improvementLoop(for agent: AgentProfile) async -> ImprovementLoop {
        func instructions(_ name: String) -> String {
            agents.first { $0.name == name }?.instructions
                ?? DefaultTeam.agents.first { $0.name == name }!.instructions
        }
        var skills: [Skill] = []
        for name in agent.skills {
            if let skill = try? await engine.stores.skills.skill(name: name) { skills.append(skill) }
        }
        return ImprovementLoop(
            model: engine.backend.model,
            verifierInstructions: instructions("Verifier"),
            coachInstructions: instructions("Coach"),
            modelID: agent.model,
            context: Skill.promptSection(skills)
        )
    }

    func answerKey(of agentID: UUID) async -> [AnswerKeyCase] {
        (try? await engine.stores.improvement.answerKey(agentID: agentID)) ?? []
    }

    /// Returns nil when saved, else why not.
    func saveAnswerKey(_ cases: [AnswerKeyCase], for agentID: UUID) async -> String? {
        do {
            try await engine.stores.improvement.saveAnswerKey(agentID: agentID, cases: cases)
            return nil
        } catch {
            return AppModel.message(error)
        }
    }

    func agentVersions(_ agentID: UUID) async -> [AgentVersion] {
        (try? await engine.stores.improvement.versions(agentID: agentID)) ?? []
    }

    /// Makes `instructions` the agent's live instructions and records the version (the first
    /// accepted change also records the version it replaces, so history starts at the original).
    func acceptInstructions(
        _ instructions: String,
        change: String,
        passed: Int?,
        total: Int?,
        for agentID: UUID,
        previous: (instructions: String, passed: Int?, total: Int?)
    ) async -> String {
        do {
            guard var agent = agents.first(where: { $0.id == agentID }) else { return "That agent is gone." }
            let store = engine.stores.improvement
            if try await store.versions(agentID: agentID).isEmpty {
                _ = try await store.addVersion(
                    AgentVersionDraft(
                        agentID: agentID,
                        instructions: previous.instructions,
                        change: "The instructions before the first accepted change",
                        passed: previous.passed,
                        total: previous.total
                    )
                )
            }
            let version = try await store.addVersion(
                AgentVersionDraft(
                    agentID: agentID,
                    instructions: instructions,
                    change: change,
                    passed: passed,
                    total: total
                )
            )
            agent.instructions = instructions
            try await engine.stores.agents.saveAgent(agent)
            try await engine.stores.audit.append(
                AuditDraft(
                    actor: .user,
                    action: .agentSaved,
                    detail: try AuditDetail([
                        "agent": .string(agentID.uuidString), "version": .int(Int64(version.version)),
                        "source": .string("improvement"),
                    ])
                )
            )
            await loadAgents()
            return "Accepted as version \(version.version). New tasks use it."
        } catch {
            return "Not accepted: \(AppModel.message(error))"
        }
    }

    // MARK: Improvement memory (SE-001, D-082)

    /// What earlier runs on this agent learned, for the Coach (never held-out results).
    func improvementDigest(_ agentID: UUID) async -> String {
        (try? await ImprovementMemory.digest(scope: .agent(agentID), memory: engine.stores.memory, limit: 30))
            ?? ""
    }

    /// SE-001c: the agent's memory and mined evidence for the Memory tab (mines first, so the
    /// counts are current). Empty when the memory can't be read.
    func improvementOverview(_ agentID: UUID) async -> ImprovementMemoryOverview {
        _ = await problemDigest(agentID)
        let entries = (try? await engine.stores.memory.memory(scope: .agent(agentID), limit: 50)) ?? []
        let evidence = (try? await engine.stores.memory.evidence(scope: .agent(agentID), limit: 500)) ?? []
        return ImprovementMemoryOverview(entries: entries, evidence: evidence)
    }

    /// SE-001c: changes the memory says not to try again (the selector's screen).
    func refutedChanges(_ agentID: UUID) async -> [String] {
        let entries = (try? await engine.stores.memory.memory(scope: .agent(agentID), limit: 200)) ?? []
        return ImprovementMemory.refutedChanges(entries)
    }

    /// SE-006: the Improver's pending proposals for an agent.
    func improverProposals(_ agentID: UUID) async -> [ImproverProposal] {
        (try? await engine.stores.memory.proposals(agentID: agentID, status: .pending)) ?? []
    }

    /// D-099: the tasks a proposal cites, as (id, first line of the request, state).
    func citedTasks(_ ids: [UUID]) async -> [(id: UUID, title: String, state: TaskState)] {
        var out: [(id: UUID, title: String, state: TaskState)] = []
        for id in ids {
            guard let task = try? await engine.stores.tasks.task(id: id) else { continue }
            let first = task.request.split(whereSeparator: \.isNewline).first.map(String.init) ?? "Task"
            out.append((id, String(first.prefix(90)), task.state))
        }
        return out
    }

    // MARK: Lessons (SE-001c, D-100)

    func lessons(_ agentID: UUID) async -> [ImprovementLesson] {
        (try? await engine.stores.memory.lessons(scope: .agent(agentID), status: nil))?
            .filter { $0.status != .discarded } ?? []
    }

    /// Drafts up to five lessons from the agent's memory on its model; they wait as proposed
    /// until the user keeps or discards each. Returns nil when drafted, else why not.
    func draftLessons(for agent: AgentProfile) async -> String? {
        do {
            let scope = ImprovementScope.agent(agent.id)
            let entries = try await engine.stores.memory.memory(scope: scope, limit: 30)
            let memory = ImprovementMemory.digest(entries)
            let causes = entries.filter { $0.hypothesis.status != .refuted }.map(\.hypothesis.rootCause)
            let ruledOut = entries.filter { $0.hypothesis.status == .refuted }.map(\.hypothesis.rootCause)
            let drafted = try await improvementLoop(for: agent).draftLessons(
                memory: memory,
                causes: causes,
                ruledOut: ruledOut
            )
            try await engine.stores.memory.addLessons(
                drafted.map { ImprovementLesson(scope: scope, text: $0.text, causes: $0.causes) }
            )
            return nil
        } catch {
            return AppModel.message(error)
        }
    }

    func setLessonStatus(_ id: UUID, _ status: LessonStatus) async {
        do { try await engine.stores.memory.setLessonStatus(id: id, status) } catch {
            report(error, doing: "update the lesson")
        }
    }

    func setProposalStatus(_ id: UUID, _ status: ProposalStatus) async {
        do {
            try await engine.stores.memory.setProposalStatus(id: id, status)
        } catch {
            report(error, doing: "update the Improver's proposal")
        }
    }

    /// SE-002: problems in the agent's latest real tasks, mined and stored as evidence; the
    /// digest (labels and counts, no task content) goes to the Coach. Empty when mining fails.
    func problemDigest(_ agentID: UUID) async -> String {
        do {
            return try await ProblemMiner.refresh(agentID: agentID, stores: engine.stores)
        } catch {
            report(error, doing: "read the agent's task history for the Coach")
            return ""
        }
    }

    /// Records every round of a run; returns the id of the attempt waiting for the user's decision.
    func rememberImprovement(_ result: ImprovementResult, agent: AgentProfile) async -> UUID? {
        let model = agent.model ?? engine.backend.model.modelName
        let attempts = ImprovementMemory.attempts(
            from: result,
            scope: .agent(agent.id),
            provenance: ImprovementProvenance(
                proposerModel: model,
                workerModel: model,
                evaluation: "answer key"
            )
        )
        guard !attempts.isEmpty else { return nil }
        do {
            let ids = try await engine.stores.memory.record(attempts)
            return zip(attempts, ids).first { $0.0.decision == .pending }?.1
        } catch {
            report(error, doing: "remember the improvement run")
            return nil
        }
    }

    /// The user's decision on the attempt they were shown.
    func decideImprovement(_ attemptID: UUID?, accepted: Bool) async {
        guard let attemptID else { return }
        do {
            try await engine.stores.memory.decide(attemptID: attemptID, accepted ? .accepted : .rejected)
        } catch {
            report(error, doing: "record the decision in the improvement memory")
        }
    }
}
