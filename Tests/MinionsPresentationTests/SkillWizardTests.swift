import Foundation
import MinionsCore
import MinionsEngine
import MinionsPresentation
import Testing

// p8-skills (RT-018): the skills wizard and an agent's skills.
@Suite struct SkillWizardTests {
    @Test func aReplyBecomesAValidDraft() throws {
        let reply = """
            <think>planning</think>Here: {"name": "Release Notes", "description": "Write release notes.", "instructions": "List user-visible changes first."}
            """
        let draft = try SkillWizard.parse(reply)
        #expect(draft.name == "release-notes")
        #expect(draft.description == "Write release notes.")
        #expect(draft.problems.isEmpty)
    }

    @Test func refiningKeepsTheResourcesAndSendsTheCurrentSkillAsData() throws {
        let current = SkillDraft(name: "a", description: "b", instructions: "c", resources: ["x.md": "y"])
        let messages = SkillWizard.messages(purpose: "shorter", current: current)
        #expect(messages.count == 2)
        #expect(messages[1].content.contains(#""instructions":"c""#))
        let draft = try SkillWizard.parse(
            #"{"name": "a", "description": "b", "instructions": "d"}"#,
            keeping: current
        )
        #expect(draft.resources == ["x.md": "y"])
    }

    @Test func badRepliesAreRejected() {
        for reply in [
            "no json", "{not json}", #"{"name": "a", "description": "b"}"#,
            #"{"name": "!!!", "description": "b", "instructions": "c"}"#,
        ] {
            #expect(throws: SkillWizard.DraftError.self) { try SkillWizard.parse(reply) }
        }
    }

    @Test func slugs() {
        #expect(SkillWizard.slug("  Code Review!! v2 ") == "code-review-v2")
        #expect(SkillWizard.slug("---") == "")
    }

    @Test func anAgentDraftTogglesSkillsUpToTheLimit() {
        var draft = AgentDraft(AgentProfile(name: "A", instructions: "x", skills: ["a"]))
        #expect(!draft.isChanged)
        draft.toggle(skill: "b")
        #expect(draft.skills == ["a", "b"] && draft.isChanged)
        draft.toggle(skill: "a")
        #expect(draft.profile().skills == ["b"])
        for index in 0..<20 { draft.toggle(skill: "s\(index)") }
        #expect(draft.skills.count == Skill.maxPerAgent)
    }
}
