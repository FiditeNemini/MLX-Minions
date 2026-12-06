import Foundation
import MinionsCore
import Testing

@testable import MinionsStore

// agent-teams (D-078): a team is a label on an agent for grouping; it grants nothing.

@Suite struct AgentTeamTests {
    @Test func teamNamesAreTrimmedOneLineAndShort() throws {
        #expect(try AgentTeam.normalize("  Novel Writing ") == "Novel Writing")
        #expect(try AgentTeam.normalize(" ") == nil)
        #expect(try AgentTeam.normalize(nil) == nil)
        #expect(throws: AgentTeamError.self) { try AgentTeam.normalize("a\nb") }
        #expect(throws: AgentTeamError.self) { try AgentTeam.normalize(String(repeating: "x", count: 61)) }
    }

    @Test func anAgentKeepsItsTeamAndCanLeaveIt() async throws {
        let store = GRDBTaskStore(database: try MinionsDatabase.inMemory())
        var agent = AgentProfile(name: "Quill", instructions: "", team: " Novel Writing ")
        try await store.saveAgent(agent)
        #expect(try await store.agent(id: agent.id)?.team == "Novel Writing")
        agent.team = ""
        try await store.saveAgent(agent)
        #expect(try await store.agent(id: agent.id)?.team == nil)
    }

    @Test func aTeamNameThatIsTooLongIsRefused() async throws {
        let store = GRDBTaskStore(database: try MinionsDatabase.inMemory())
        let agent = AgentProfile(name: "Quill", instructions: "", team: String(repeating: "x", count: 61))
        await #expect(throws: (any Error).self) { try await store.saveAgent(agent) }
    }

    @Test func profilesWithoutATeamStillDecode() throws {
        let json =
            #"{"id":"\#(UUID().uuidString)","name":"A","instructions":"","allowedCapabilities":[],"skills":[]}"#
        let profile = try JSONDecoder().decode(AgentProfile.self, from: Data(json.utf8))
        #expect(profile.team == nil)
    }
}

// UAT 28 Nov (D-080): a team's colour and its place in the list are kept with the data.
@Suite struct TeamStyleStoreTests {
    @Test func colourAndOrderAreKeptAndRenameCarriesThem() async throws {
        let store = GRDBTaskStore(database: try MinionsDatabase.inMemory())
        #expect(try await store.teamStyles().isEmpty)
        try await store.setTeamColour(.purple, for: "Novel Writing")
        try await store.setTeamOrder(["Penetration Testing", "Novel Writing"])
        var styles = try await store.teamStyles()
        #expect(styles.map(\.name) == ["Penetration Testing", "Novel Writing"])
        #expect(styles.first { $0.name == "Novel Writing" }?.colour == .purple)
        #expect(styles.first { $0.name == "Penetration Testing" }?.colour == nil)

        try await store.renameTeamStyle("novel writing", to: "Fiction")
        styles = try await store.teamStyles()
        #expect(styles.map(\.name) == ["Penetration Testing", "Fiction"])
        #expect(styles.last?.colour == .purple)

        try await store.setTeamColour(nil, for: "Fiction")
        #expect(try await store.teamStyles().last?.colour == nil)
    }

    @Test func renamingOntoAnExistingTeamKeepsThatTeamsStyle() async throws {
        let store = GRDBTaskStore(database: try MinionsDatabase.inMemory())
        try await store.setTeamColour(.red, for: "A")
        try await store.setTeamColour(.blue, for: "B")
        try await store.renameTeamStyle("A", to: "B")
        let styles = try await store.teamStyles()
        #expect(styles.map(\.name) == ["B"])
        #expect(styles.first?.colour == .blue)
        try await store.renameTeamStyle("B", to: " ")
        #expect(try await store.teamStyles().isEmpty, "a blank name ungroups: the style goes")
    }

    @Test func badNamesAreRefused() async throws {
        let store = GRDBTaskStore(database: try MinionsDatabase.inMemory())
        await #expect(throws: (any Error).self) { try await store.setTeamColour(.red, for: "a\nb") }
        await #expect(throws: (any Error).self) { try await store.setTeamOrder(["ok", "a\u{0}b"]) }
    }

    @Test func unknownColoursReadAsNone() throws {
        #expect(TeamColour(rawValue: "chartreuse") == nil)
        #expect(TeamColour.allCases.count == 12)
    }
}
