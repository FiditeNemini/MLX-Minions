import Foundation
import MinionsCore
import Testing

@testable import MinionsPresentation

// p6-agents (RT-010): editing an agent profile, and the wizard that drafts its text with the
// local model. The model drafts text only; grants stay the user's choice; nothing is saved here.

private let scout = AgentProfile(name: "Scout", instructions: "Look around.", allowedCapabilities: [.sandbox])

@Suite struct AgentDraftTests {
    @Test func startsFromTheProfileAndKnowsWhenItChanged() {
        var draft = AgentDraft(scout)
        #expect(!draft.isChanged)
        draft.instructions = "Look harder."
        #expect(draft.isChanged)
        draft.toggle(.webSearch)
        #expect(draft.allowed == [.sandbox, .webSearch])
    }

    @Test func problemsSayWhatIsWrong() {
        var draft = AgentDraft(scout)
        draft.name = "  "
        draft.instructions = ""
        #expect(
            draft.problems(otherNames: []) == ["Give the agent a name.", "Write the agent's instructions."]
        )
        draft.name = "scout "
        draft.instructions = "x"
        #expect(draft.problems(otherNames: ["Scout"]) == ["Another agent is called Scout."])
        draft.name = String(repeating: "n", count: TaskLimits.maxNameBytes + 1)
        #expect(draft.problems(otherNames: []) == ["The name is too long."])
        draft.name = "two\nlines"
        #expect(draft.problems(otherNames: []) == ["The name must be one line."])
    }

    @Test func savingKeepsTheIDAndTrims() {
        var draft = AgentDraft(scout)
        draft.name = "  Scout 2 "
        draft.instructions = " Be kind. \n"
        let profile = draft.profile()
        #expect(profile.id == scout.id)
        #expect(profile.name == "Scout 2")
        #expect(profile.instructions == "Be kind.")
        #expect(profile.allowedCapabilities == [.sandbox])
        #expect(AgentDraft.new().profile().id != scout.id)
    }

    @Test func grantGroupsMatchTheComposerChips() {
        #expect(
            AgentDraft.grantGroups.map(\.title) == [
                "Workspace", "Edits", "Sandbox", "Web", "Onion", "Messaging", "Delegation", "Improvement",
            ]
        )
    }
}

@Suite struct AgentWizardTests {
    @Test func theRequestHoldsOnlyTheWizardInputs() {
        let messages = AgentWizard.messages(purpose: "Reviews Swift code", current: nil)
        #expect(messages.count == 2)
        #expect(messages[0].role == .system && messages[0].content.contains("ONLY one JSON object"))
        #expect(messages[1].content == "Agent purpose and requirements:\nReviews Swift code")
        let refine = AgentWizard.messages(purpose: "Be terser", current: AgentDraft(scout))
        #expect(refine[0].content.contains("revise it rather than starting over"))
        #expect(refine[1].content.contains(#""name":"Scout""#))
        #expect(refine[1].content.hasSuffix("Requested changes:\nBe terser"))
    }

    @Test func parsesTheObjectPastReasoningAndFences() throws {
        let text =
            #"<think>{"name":"no"}</think>```json\n{"name":" Reviewer ","purpose":"Reviews code.","instructions":"Read the diff."}\n```"#
        let result = try AgentWizard.parse(text)
        #expect(result.name == "Reviewer")
        #expect(result.purpose == "Reviews code.")
        #expect(result.instructions == "Read the diff.")
    }

    @Test func rejectsWhatIsNotAValidProfile() {
        for bad in [
            "no json here", "{not json}", #"{"name":"n","purpose":"p"}"#,
            #"{"name":"","purpose":"p","instructions":"i"}"#,
            #"{"name":"a\nb","purpose":"p","instructions":"i"}"#,
            "{\"name\":\"n\",\"purpose\":\"p\",\"instructions\":\"" + String(repeating: "x", count: 16_385)
                + "\"}",
        ] {
            #expect(throws: AgentWizard.DraftError.self, "\(bad.prefix(40))") { try AgentWizard.parse(bad) }
        }
    }

    @Test func applyingADraftKeepsGrantsAndID() throws {
        var draft = AgentDraft(scout)
        let result = try AgentWizard.parse(#"{"name":"Scout","purpose":"p","instructions":"New text."}"#)
        draft.apply(result)
        #expect(draft.instructions == "New text.")
        #expect(draft.allowed == [.sandbox])
        #expect(draft.profile().id == scout.id)
    }

    @Test func theToolsetIsKeptAndCountsAsAChange() {
        var draft = AgentDraft(AgentProfile(name: "A", instructions: "x", toolset: "csv-kit"))
        #expect(draft.toolset == "csv-kit" && !draft.isChanged)
        draft.toolset = nil
        #expect(draft.isChanged)
        #expect(draft.profile().toolset == nil)
    }
}
