import Foundation
import MinionsCore
import MinionsPresentation
import Testing

// D-081: model limits only lower a model's window; an agent asking for more is told the model's
// limit applies.

@Suite struct ContextLimitChoicesTests {
    @Test func labelsReadAsK() {
        #expect(ContextLimitChoices.label(32_768) == "32K")
        #expect(ContextLimitChoices.label(262_144) == "256K")
        #expect(ContextLimitChoices.modelDefaultLabel(native: 262_144) == "Default (32K)")
        #expect(ContextLimitChoices.modelDefaultLabel(native: 16_384) == "Default (16K)")
        #expect(ContextLimitChoices.modelDefaultLabel(native: nil) == "Default (32K)")
        #expect(ContextLimitChoices.fullLabel(262_144) == "256K tokens (the model's full window)")
    }

    // User, 28 Nov (D-083): MLX models default to 32K; any size up to the model's window can be
    // chosen, the full window included.
    @Test func modelChoicesGoUpToTheWindowWithoutRepeatingTheDefault() {
        #expect(ContextLimitChoices.modelChoices(native: 16_384) == [8192])
        #expect(
            ContextLimitChoices.modelChoices(native: 262_144) == [8192, 16_384, 65_536, 131_072, 262_144]
        )
        #expect(ContextLimitChoices.modelChoices(native: 100_000) == [8192, 16_384, 65_536, 100_000])
        #expect(ContextLimitChoices.modelChoices(native: nil) == [8192, 16_384, 65_536, 131_072, 262_144])
        #expect(ContextLimitChoices.modelChoices(native: 16_384, current: 12_000) == [8192, 12_000])
    }

    @Test func anAgentAskingForMoreIsToldTheModelsLimitApplies() {
        #expect(ContextLimitChoices.agentNote(agent: 65_536, modelLimit: 16_384)?.contains("16K") == true)
        #expect(ContextLimitChoices.agentNote(agent: 32_768, modelLimit: 262_144) == nil)
        #expect(ContextLimitChoices.agentNote(agent: nil, modelLimit: 16_384) == nil)
        #expect(ContextLimitChoices.agentNote(agent: 65_536, modelLimit: nil) == nil)
    }

    @Test func anUnlistedAgentLimitStaysChoosable() {
        #expect(ContextLimitChoices.agentChoices(current: 50_000).contains(50_000))
        #expect(ContextLimitChoices.agentChoices(current: nil) == ContextLimitChoices.sizes)
    }

    @Test func theDraftCarriesTheLimit() {
        var draft = AgentDraft(AgentProfile(name: "Quill", instructions: "Write."))
        #expect(!draft.isChanged)
        draft.contextLimit = 32_768
        #expect(draft.isChanged)
        #expect(draft.profile().contextLimit == 32_768)
        draft.contextLimit = 5
        #expect(draft.profile().contextLimit == nil, "an impossible limit isn't saved")
    }
}

// BUG-09: an agent isn't offered more context than its model allows.
@Test func agentChoicesStopBelowTheModelsLimit() {
    #expect(ContextLimitChoices.agentChoices(current: nil, modelLimit: 32_768) == [8192, 16_384])
    // Already set above the limit: it stays visible (the note explains it), nothing else above.
    #expect(ContextLimitChoices.agentChoices(current: 65_536, modelLimit: 32_768) == [8192, 16_384, 65_536])
    #expect(ContextLimitChoices.agentChoices(current: nil, modelLimit: nil) == ContextLimitChoices.sizes)
}
