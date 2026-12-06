import Foundation
import MinionsCore
import MinionsEngine
import Testing

@testable import MinionsPresentation

// p8-templates (RT-019): a template refills the composer; the composer's rules still decide.
@Suite struct TemplateTests {
    let scout = AgentProfile(
        name: "Scout",
        instructions: "x",
        allowedCapabilities: [.workspaceRead, .webSearch, .webFetch]
    )

    @Test func aTemplateFromATaskKeepsWhatItAskedFor() {
        let task = TaskRecord(
            id: UUID(),
            agentID: scout.id,
            request: "Summarise the README\nin three bullets",
            state: .completed,
            grants: [.workspaceRead],
            createdAt: Date(),
            updatedAt: Date(),
            workspace: URL(fileURLWithPath: "/tmp/project"),
            taskType: .writing
        )
        let template = TaskTemplate.from(task)
        #expect(template.name == "Summarise the README")
        #expect(template.request == task.request)
        #expect(template.grants == [.workspaceRead])
        #expect(template.workspacePath == "/tmp/project")
        #expect(template.taskType == .writing)
    }

    @Test func applyingKeepsOnlyGrantsTheAgentAndSettingsAllowNow() {
        let template = TaskTemplate(
            name: "Research",
            agentID: scout.id,
            request: "Find X",
            grants: [.webSearch, .webFetch, .sandbox],
            taskType: .research
        )
        var draft = TaskDraft(agent: nil, webEnabled: false)
        draft.apply(template, agents: [scout])
        #expect(draft.agent?.id == scout.id)
        #expect(draft.request == "Find X")
        #expect(draft.taskType == .research)
        #expect(draft.grants.isEmpty)  // web is off; the sandbox isn't allowed for Scout

        var withWeb = TaskDraft(agent: nil, webEnabled: true)
        withWeb.apply(template, agents: [scout])
        #expect(withWeb.grants == [.webSearch, .webFetch])
    }

    @Test func aMissingAgentLeavesTheChoiceToTheUser() {
        let template = TaskTemplate(name: "T", agentID: UUID(), request: "r", grants: [], taskType: .general)
        var draft = TaskDraft(agent: scout, webEnabled: false)
        draft.apply(template, agents: [scout])
        #expect(draft.agent == nil)
        #expect(draft.problems.contains("Choose an agent."))
    }

    @Test func templatesAreValidated() {
        #expect(
            TaskTemplate(name: " ", agentID: UUID(), request: "r", grants: [], taskType: .general).problems
                == ["Give the template a name."]
        )
        #expect(
            TaskTemplate(name: "n", agentID: UUID(), request: "", grants: [], taskType: .general).problems
                == ["Say what the task is."]
        )
    }
}
