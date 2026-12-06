import Foundation
import MinionsCore
import Testing

@testable import MinionsPresentation

// p6-tasks: the composer for a new task and for Continue. It only offers what the queue would
// accept (agent's allowed grants, the web switch), and says why something is not offered.

private let scout = AgentProfile(
    name: "Scout",
    instructions: "Look around.",
    allowedCapabilities: [.workspaceRead, .sandbox, .webSearch, .webFetch]
)

@Suite struct TaskDraftTests {
    // D-056: the Onion chip needs the agent's allowance, the web switch and Tor running, and
    // brings the Web grant with it (onion pages are opened by web_fetch).
    @Test func theOnionChipNeedsWebAndTorAndBringsWebWithIt() {
        let researcher = AgentProfile(
            name: "R",
            instructions: "x",
            allowedCapabilities: [.webSearch, .webFetch, .webOnion]
        )
        var draft = TaskDraft(agent: researcher, webEnabled: true)
        #expect(
            draft.availability(.onion)
                == .unavailable("Onion sites need the MLX-Minions exit with Tor (Settings ▸ Web ▸ Exit).")
        )
        draft.onionEnabled = true
        #expect(draft.availability(.onion) == .available)
        draft.toggle(.onion)
        #expect(draft.grants == [.webSearch, .webFetch, .webOnion])
        draft.toggle(.web)
        #expect(draft.grants.isEmpty)
        draft.toggle(.onion)
        draft.onionEnabled = false
        #expect(draft.grants == [.webSearch, .webFetch])
        #expect(
            TaskDraft(agent: scout, webEnabled: true).availability(.onion)
                == .unavailable("Scout isn't allowed to open onion sites.")
        )
    }

    @Test func chipsFollowTheAgentAndTheWebSwitch() {
        var draft = TaskDraft(agent: scout, webEnabled: false)
        #expect(draft.availability(.workspace) == .available)
        #expect(
            draft.availability(.messaging) == .unavailable("Scout isn't allowed to message other agents.")
        )
        #expect(draft.availability(.web) == .unavailable("Web access is switched off (Settings ▸ Web)."))
        draft.webEnabled = true
        #expect(draft.availability(.web) == .available)
        #expect(
            TaskDraft(agent: nil, webEnabled: true).availability(.web)
                == .unavailable("Choose an agent first.")
        )
    }

    @Test func aChipGrantsItsCapabilities() {
        var draft = TaskDraft(agent: scout, webEnabled: true)
        draft.toggle(.web)
        #expect(draft.grants == [.webSearch, .webFetch])
        draft.toggle(.web)
        #expect(draft.grants.isEmpty)
        draft.toggle(.messaging)  // not allowed: nothing happens
        #expect(draft.grants.isEmpty)
    }

    @Test func switchingAgentDropsGrantsTheNewOneMayNotHold() {
        var draft = TaskDraft(agent: scout, webEnabled: true)
        draft.toggle(.sandbox)
        draft.toggle(.web)
        draft.agent = AgentProfile(name: "Quiet", instructions: "x", allowedCapabilities: [.sandbox])
        #expect(draft.grants == [.sandbox])
    }

    @Test func problemsSayWhatIsMissing() {
        var draft = TaskDraft(agent: nil, webEnabled: false)
        #expect(draft.problems == ["Choose an agent.", "Say what the task is."])
        draft.agent = scout
        draft.request = "  \n "
        #expect(draft.problems == ["Say what the task is."])
        draft.request = "Read the README"
        draft.toggle(.workspace)
        #expect(draft.problems == ["Choose a folder for workspace access."])
        draft.workspace = URL(fileURLWithPath: "/tmp/project", isDirectory: true)
        #expect(draft.problems.isEmpty)
        draft.request = String(repeating: "x", count: TaskLimits.maxRequestBytes + 1)
        #expect(draft.problems == ["The request is too long."])
    }

    @Test func aReadyDraftBecomesANewTask() throws {
        var draft = TaskDraft(agent: scout, webEnabled: false)
        draft.request = "  Read the README  "
        draft.toggle(.sandbox)
        let new = try draft.newTask(budget: TaskBudget(maxSteps: 5))
        #expect(new.agentID == scout.id)
        #expect(new.request == "Read the README")
        #expect(new.grants == [.sandbox])
        #expect(new.budget.maxSteps == 5)
        #expect(throws: DraftError.self) { try TaskDraft(agent: nil, webEnabled: false).newTask() }
    }

    @Test func continueIsOfferedForFinishedTopLevelTasksOnly() {
        func task(_ state: TaskState, parent: UUID? = nil) -> TaskRecord {
            TaskRecord(
                id: UUID(),
                agentID: scout.id,
                request: "r",
                state: state,
                parentID: parent,
                createdAt: .now,
                updatedAt: .now
            )
        }
        #expect(FollowUpDraft.canContinue(task(.completed)))
        #expect(FollowUpDraft.canContinue(task(.failed)))
        #expect(FollowUpDraft.canContinue(task(.cancelled)))
        #expect(!FollowUpDraft.canContinue(task(.running)))
        #expect(!FollowUpDraft.canContinue(task(.waiting)))
        #expect(!FollowUpDraft.canContinue(task(.completed, parent: UUID())))
        #expect(FollowUpDraft(text: " ").problems == ["Write a follow-up."])
        #expect(
            FollowUpDraft(text: String(repeating: "y", count: TaskLimits.maxFollowUpBytes + 1)).problems
                == ["The follow-up is too long."]
        )
        #expect(FollowUpDraft(text: "And the tests?").problems.isEmpty)
    }

    @Test func answersMustSaySomething() {
        #expect(AnswerDraft(text: "  ").problems == ["Write an answer."])
        #expect(AnswerDraft(text: "main").problems.isEmpty)
    }
}
