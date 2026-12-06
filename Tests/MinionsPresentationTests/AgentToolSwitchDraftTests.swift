import MinionsCore
import Testing

@testable import MinionsPresentation

/// D-129: the agent editor's tool switches round-trip and mark the draft changed.
@Suite struct AgentToolSwitchDraftTests {
    @Test func switchingAToolOffIsSavedWithTheAgent() {
        var profile = AgentProfile(
            name: "Scout",
            instructions: "Look.",
            allowedCapabilities: [.webSearch, .webFetch]
        )
        profile.disabledTools = ["web_fetch"]
        var draft = AgentDraft(profile)
        #expect(!draft.isOn(tool: "web_fetch") && draft.isOn(tool: "web_search"))
        #expect(!draft.isChanged)
        draft.toggle(tool: "web_search")
        #expect(draft.isChanged)
        #expect(draft.profile().disabledTools == ["web_fetch", "web_search"])
        draft.toggle(tool: "web_fetch")
        #expect(draft.profile().disabledTools == ["web_search"])
    }
}
