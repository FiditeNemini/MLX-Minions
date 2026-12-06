import Foundation
import MinionsCore
import MinionsEngine
import MinionsPresentation

/// What the Tasks page does (p6-tasks): every action goes through the one `TaskQueue`, which
/// checks grants, the web switch and states again; the screens only offer what it would accept.
extension AppModel {
    /// The agent offered when none exists yet; saved only when the user asks (the composer's
    /// "Create Scout" button). Same instructions as `minions-mlx task run`'s default.
    static func defaultAgent() -> AgentProfile {
        AgentProfile(
            name: "Scout",
            instructions: "You are a careful assistant. Be brief.",
            allowedCapabilities: [.workspaceRead, .sandbox, .webSearch, .webFetch]
        )
    }

    func loadAgents() async {
        do {
            agents = try await engine.stores.agents.agents().sorted { $0.name < $1.name }
            teamStyles = try await engine.stores.agents.teamStyles()
        } catch {
            report(error, doing: "read the agents")
        }
        await syncObserverNames()
    }

    func createDefaultAgent() async -> AgentProfile? {
        let agent = Self.defaultAgent()
        do {
            try await engine.stores.agents.saveAgent(agent)
            await loadAgents()
            return agent
        } catch {
            report(error, doing: "create the Scout agent")
            return nil
        }
    }

    func detail(of id: UUID) async -> TaskDetail? {
        do { return try await engine.stores.tasks.detail(id: id) } catch {
            report(error, doing: "read the task")
            return nil
        }
    }

    /// Submits the draft; selects the new task. Returns false (and says why) if the queue refused.
    func submit(_ draft: TaskDraft) async -> Bool {
        do {
            var draft = draft
            // D-125: a project typed as an existing one's spelling variant files under that one.
            draft.project = canonicalProject(draft.project) ?? ""
            let task = try await queue.submit(try draft.newTask())
            tasks.upsert(task)
            selectedTaskID = task.id
            return true
        } catch {
            report(error, doing: "start the task")
            return false
        }
    }

    func answer(_ taskID: UUID, _ draft: AnswerDraft) async -> Bool {
        do {
            tasks.upsert(try await queue.answer(taskID: taskID, text: draft.trimmed))
            return true
        } catch {
            report(error, doing: "send the answer")
            return false
        }
    }

    func cancel(_ taskID: UUID) async {
        do { try await queue.cancel(taskID: taskID) } catch { report(error, doing: "cancel the task") }
    }

    func continueTask(_ taskID: UUID, _ draft: FollowUpDraft) async -> Bool {
        do {
            let task = try await queue.continueTask(
                ContinueTask(
                    taskID: taskID,
                    followUp: draft.trimmed,
                    grants: nil,
                    budget: TaskBudget(),
                    images: draft.images
                )
            )
            tasks.upsert(task)
            selectedTaskID = task.id
            return true
        } catch {
            report(error, doing: "continue the task")
            return false
        }
    }

    /// The task's changes for review (ST-002); nil when it has none to review or isn't stopped.
    func changes(of taskID: UUID) async -> ChangeReview? {
        do { return try await engine.changes(taskID: taskID) } catch let error as WorkspaceChangeError {
            switch error {
            case .nothingToReview, .taskNotStopped: return nil
            default:
                report(error, doing: "read the task's changes")
                return nil
            }
        } catch {
            report(error, doing: "read the task's changes")
            return nil
        }
    }

    struct ApplyOutcome {
        var message: String
    }

    /// Applies exactly the files the user chose, quoting the revision they reviewed. The engine
    /// checks the whole selection first (a conflict refuses it all), then writes file by file.
    func applyChanges(_ taskID: UUID, revision: UUID, paths: [String]) async -> ApplyOutcome {
        do {
            let report = try await engine.applyChanges(taskID: taskID, revision: revision, paths: paths)
            var message = "Applied \(report.applied.count) file\(report.applied.count == 1 ? "" : "s")."
            if let failure = report.failure {
                message +=
                    " Then: \(failure.errorDescription ?? "\(failure)") Not applied: \(report.notApplied.joined(separator: ", "))."
            }
            return ApplyOutcome(message: message)
        } catch {
            let why = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            return ApplyOutcome(message: "Nothing was applied. \(why)")
        }
    }

    func report(_ error: any Error, doing what: String) {
        // A view that went away cancelled its load: nothing went wrong.
        if error is CancellationError { return }
        let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        actionProblem = "Couldn't \(what): \(message)"
    }
}

/// Agents (p6-agents, RT-010).
extension AppModel {
    /// agent-team (D-043): adds the default team members whose names aren't taken.
    func addDefaultTeam() async {
        do {
            for agent in DefaultTeam.missing(from: agents) {
                try await engine.stores.agents.saveAgent(agent)
            }
        } catch {
            report(error, doing: "add the default team")
        }
        await loadAgents()
    }

    /// agent-teams (D-078): adds a team template's members whose names aren't taken.
    func addTeam(_ template: TeamTemplate) async {
        _ = await addStarterTeams([template])
    }

    /// starter-teams (D-093): adds each team's members whose names aren't taken, then its task
    /// templates whose names aren't taken, matched to the agents by name. Says what it added.
    func addStarterTeams(_ teams: [TeamTemplate]) async -> String {
        var addedAgents = 0
        do {
            for team in teams {
                for agent in team.missing(from: agents) {
                    try await engine.stores.agents.saveAgent(agent)
                    addedAgents += 1
                }
                await loadAgents()
            }
        } catch {
            report(error, doing: "add the starter teams")
            await loadAgents()
        }
        var names = Set(await templates().map(\.name))
        var addedTemplates = 0
        for team in teams {
            for template in team.taskTemplates(for: agents, existingNames: names) {
                guard await saveTemplate(template) == nil else { continue }
                names.insert(template.name)
                addedTemplates += 1
            }
        }
        return StarterTeams.outcome(agents: addedAgents, templates: addedTemplates)
    }

    /// Files agents under a team (nil or blank: no team). A label only: grants are unchanged.
    func setTeam(_ team: String?, for ids: Set<UUID>) async {
        do {
            for var agent in agents where ids.contains(agent.id) {
                agent.team = team
                try await engine.stores.agents.saveAgent(agent)
            }
        } catch {
            report(error, doing: "change the agent's team")
        }
        await loadAgents()
    }

    /// Renames a team on every agent in it (blank: they leave the team). Its colour and place
    /// go with it (D-080).
    func renameTeam(_ team: String, to newName: String) async {
        do { try await engine.stores.agents.renameTeamStyle(team, to: newName) } catch {
            report(error, doing: "rename the team")
            return
        }
        await setTeam(newName, for: Set(agents.filter { $0.team == team }.map(\.id)))
    }

    /// D-080: a team's label colour (nil: none).
    func setTeamColour(_ colour: TeamColour?, for team: String) async {
        do { try await engine.stores.agents.setTeamColour(colour, for: team) } catch {
            report(error, doing: "change the team's colour")
        }
        await loadAgents()
    }

    /// D-080: the teams in list order (every team in use, as shown now).
    func setTeamOrder(_ teams: [String]) async {
        do { try await engine.stores.agents.setTeamOrder(teams) } catch {
            report(error, doing: "move the team")
        }
        await loadAgents()
    }

    func saveAgent(_ draft: AgentDraft) async -> Bool {
        do {
            try await engine.stores.agents.saveAgent(draft.profile())
            await loadAgents()
            return true
        } catch {
            report(error, doing: "save the agent")
            return false
        }
    }

    /// An agent with task history is refused by the store (D-016); the error says so.
    func deleteAgent(_ id: UUID) async -> Bool {
        do {
            try await engine.stores.agents.deleteAgent(id: id)
            await loadAgents()
            return true
        } catch {
            report(error, doing: "delete the agent (an agent that has run tasks is kept)")
            return false
        }
    }

    /// The wizard: the local model drafts a profile's text. No tools; nothing is saved.
    func draftAgent(purpose: String, current: AgentDraft?) async throws -> AgentWizard.Result {
        let request = GenerationRequest(
            messages: AgentWizard.messages(purpose: purpose, current: current),
            maxTokens: AgentWizard.maxTokens
        )
        var text = ""
        for try await event in engine.backend.model.generate(request) {
            if case .text(let piece) = event { text += piece }
        }
        return try AgentWizard.parse(text)
    }
}

extension AppModel {
    /// User 5 Dec: Agents ▸ right-click ▸ New Task opens the composer with `agent` chosen.
    func startTask(for agent: UUID) {
        agentToStart = agent
        screen = .tasks
        composing = true
    }
}
