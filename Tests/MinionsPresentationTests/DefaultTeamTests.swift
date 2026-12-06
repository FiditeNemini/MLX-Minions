import Foundation
import MinionsCore
import Testing

@testable import MinionsPresentation

// agent-team (D-043): the default team is valid agents with least-privilege grants.
@Suite struct DefaultTeamTests {
    @Test func nineValidAgentsWithUniqueNames() {
        let team = DefaultTeam.agents
        #expect(
            team.map(\.name) == [
                "Orchestrator", "Coder", "Tester", "Docs", "Critic", "Toolsmith", "Verifier", "Coach",
                "Improver",
            ]
        )
        for agent in team {
            let others = team.filter { $0.name != agent.name }.map(\.name)
            #expect(AgentDraft(agent).problems(otherNames: others).isEmpty, "\(agent.name)")
        }
    }

    @Test func grantsAreLeastPrivilege() {
        let byName = Dictionary(
            uniqueKeysWithValues: DefaultTeam.agents.map { ($0.name, $0.allowedCapabilities) }
        )
        // Only the Orchestrator delegates; nobody gets the web by default.
        #expect(
            DefaultTeam.agents.filter { $0.allowedCapabilities.contains(.delegation) }.map(\.name) == [
                "Orchestrator"
            ]
        )
        #expect(
            DefaultTeam.agents.allSatisfy {
                !$0.allowedCapabilities.contains(.webFetch) && !$0.allowedCapabilities.contains(.webSearch)
            }
        )
        // Reviewers never run or change code; the loop's verifier and coach get no tools at all.
        #expect(byName["Critic"]?.contains(.sandbox) == false)
        #expect(byName["Verifier"]?.isEmpty == true)
        #expect(byName["Coach"]?.isEmpty == true)
        #expect(byName["Coder"]?.contains(.sandbox) == true)
        // SE-006: only the Improver reads the improvement records, and it has nothing else.
        #expect(byName["Improver"] == [.improvement])
        #expect(
            DefaultTeam.agents.filter { $0.allowedCapabilities.contains(.improvement) }.map(\.name) == [
                "Improver"
            ]
        )
        // Delegation passes on at most the parent's grants: the Orchestrator holds what its
        // specialists need.
        let specialists = ["Coder", "Tester", "Docs", "Critic"].compactMap { byName[$0] }
        #expect(specialists.allSatisfy { $0.isSubset(of: byName["Orchestrator"]!) })
    }

    @Test func addingSkipsNamesAlreadyTaken() {
        let existing = [AgentProfile(name: "coder", instructions: "mine")]
        let added = DefaultTeam.missing(from: existing)
        #expect(!added.map(\.name).contains("Coder"))
        #expect(added.count == 8)
        #expect(DefaultTeam.missing(from: DefaultTeam.agents).isEmpty)
    }

    @Test func instructionsCarryTheSafetyRules() {
        let coder = DefaultTeam.agents.first { $0.name == "Coder" }!
        #expect(coder.instructions.contains("Never change a test to make it pass"))
        let coach = DefaultTeam.agents.first { $0.name == "Coach" }!
        #expect(coach.instructions.contains("never apply a change yourself"))
        let improver = DefaultTeam.agents.first { $0.name == "Improver" }!
        #expect(improver.instructions.contains("never change an agent yourself"))
        #expect(improver.instructions.contains("Don't ask the user questions"))
        #expect(improver.team == TeamTemplate.harnessImprovement)
        #expect(coach.instructions.contains("Change exactly one thing"))
        let verifier = DefaultTeam.agents.first { $0.name == "Verifier" }!
        #expect(verifier.instructions.contains("never edit"))
    }
}

@Suite struct DemoSeedTests {
    @Test func demoTemplatesUseTheTeamAndValidate() {
        let team = DefaultTeam.agents
        let templates = DemoSeed.templates(for: team)
        #expect(templates.count == 3)
        #expect(templates.allSatisfy { $0.problems.isEmpty })
        // Each template's grants are within its agent's allowance.
        for t in templates {
            let agent = team.first { $0.id == t.agentID }!
            #expect(t.grants.isSubset(of: agent.allowedCapabilities), "\(t.name)")
        }
        #expect(DemoSeed.templates(for: []).isEmpty)
    }
}

// UAT 30 Nov: built-in instructions improve between versions, but agents already added keep
// theirs. The editor offers the built-in text for an agent of the same name when it differs.
@Suite struct BuiltInInstructionsTests {
    @Test func aChangedBuiltInIsOfferedByName() throws {
        let builtIn = try #require(DefaultTeam.agents.first { $0.name == "Improver" })
        let old = AgentProfile(name: "improver", instructions: "An older version.")
        #expect(DefaultTeam.newerInstructions(for: old) == builtIn.instructions)
        let current = AgentProfile(name: "Improver", instructions: builtIn.instructions + "\n")
        #expect(DefaultTeam.newerInstructions(for: current) == nil)
        #expect(DefaultTeam.newerInstructions(for: AgentProfile(name: "Mine", instructions: "x")) == nil)
        // Team templates count too.
        let author = try #require(TeamTemplate.all.flatMap(\.agents).first { $0.name == "Author" })
        #expect(
            DefaultTeam.newerInstructions(for: AgentProfile(name: "Author", instructions: "y"))
                == author.instructions
        )
    }
}
