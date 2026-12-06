import Foundation
import MinionsCore
import Testing

@testable import MinionsStore

// D-081: an agent may use less context than its model allows (nil: the model's limit).

@Suite struct AgentContextLimitTests {
    @Test func limitsAreNilOrASensibleSize() throws {
        #expect(try AgentContextLimit.normalize(nil) == nil)
        #expect(try AgentContextLimit.normalize(0) == nil, "0 means the model's limit")
        #expect(try AgentContextLimit.normalize(32_768) == 32_768)
        #expect(throws: AgentContextLimitError.self) { try AgentContextLimit.normalize(1000) }
        #expect(throws: AgentContextLimitError.self) { try AgentContextLimit.normalize(-5) }
        #expect(throws: AgentContextLimitError.self) { try AgentContextLimit.normalize(20_000_000) }
    }

    @Test func anAgentKeepsItsLimitAndCanDropIt() async throws {
        let store = GRDBTaskStore(database: try MinionsDatabase.inMemory())
        var agent = AgentProfile(name: "Quill", instructions: "", contextLimit: 65_536)
        try await store.saveAgent(agent)
        #expect(try await store.agent(id: agent.id)?.contextLimit == 65_536)
        agent.contextLimit = nil
        try await store.saveAgent(agent)
        #expect(try await store.agent(id: agent.id)?.contextLimit == nil)
    }

    @Test func anImpossibleLimitIsRefused() async throws {
        let store = GRDBTaskStore(database: try MinionsDatabase.inMemory())
        let agent = AgentProfile(name: "Quill", instructions: "", contextLimit: 100)
        await #expect(throws: (any Error).self) { try await store.saveAgent(agent) }
    }

    @Test func profilesWithoutALimitStillDecode() throws {
        let json =
            #"{"id":"\#(UUID().uuidString)","name":"A","instructions":"","allowedCapabilities":[],"skills":[]}"#
        let profile = try JSONDecoder().decode(AgentProfile.self, from: Data(json.utf8))
        #expect(profile.contextLimit == nil)
    }
}

/// D-129: an agent's switched-off tools are stored with it; older profiles decode without them.
@Suite struct AgentDisabledToolsTests {
    @Test func anAgentKeepsItsSwitchedOffTools() async throws {
        let store = GRDBTaskStore(database: try MinionsDatabase.inMemory())
        var agent = AgentProfile(name: "Quill", instructions: "", allowedCapabilities: [.sandbox])
        agent.disabledTools = ["run_command", "toolset__lint"]
        try await store.saveAgent(agent)
        #expect(try await store.agent(id: agent.id)?.disabledTools == ["run_command", "toolset__lint"])
        agent.disabledTools = []
        try await store.saveAgent(agent)
        #expect(try await store.agent(id: agent.id)?.disabledTools == [])
    }

    @Test func aBadToolNameIsRefused() async throws {
        let store = GRDBTaskStore(database: try MinionsDatabase.inMemory())
        var agent = AgentProfile(name: "Quill", instructions: "")
        agent.disabledTools = ["rm -rf /"]
        await #expect(throws: (any Error).self) { try await store.saveAgent(agent) }
    }

    @Test func olderProfilesDecodeWithEverythingOn() throws {
        let json =
            #"{"id":"\#(UUID().uuidString)","name":"A","instructions":"","allowedCapabilities":[],"skills":[]}"#
        #expect(try JSONDecoder().decode(AgentProfile.self, from: Data(json.utf8)).disabledTools == [])
    }
}
