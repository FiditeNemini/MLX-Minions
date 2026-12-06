import Foundation
import MinionsCore
import Testing

@testable import MinionsPresentation

// agent-teams (D-078): team templates are valid agents with unique names and least privilege.
@Suite struct TeamTemplateTests {
    @Test func eighteenTeamsWhoseMembersCarryTheirTeam() {
        let teams = TeamTemplate.all
        #expect(
            teams.map(\.name) == [
                "Coding", "Harness Improvement", "Novel Writing", "Penetration Testing",
                "Research & Analysis", "Data Analysis", "Documents & PDFs", "Technical Writing",
                "Code Review & QA", "Product & UX", "Content & Marketing", "Learning & Tutoring",
                "Personal Productivity", "Translation & Localisation", "Infrastructure as Code",
                "Incident Response", "Security Hygiene", "Xcode & Swift",
            ]
        )
        #expect(Set(teams.map(\.name)).count == teams.count)
        for team in teams { #expect(team.agents.allSatisfy { $0.team == team.name }, "\(team.name)") }
        #expect(teams[0].agents.count + teams[1].agents.count == DefaultTeam.agents.count)
    }

    @Test func everyMemberIsAValidAgentWithAUniqueName() {
        let everyone = TeamTemplate.all.flatMap(\.agents)
        #expect(Set(everyone.map { $0.name.lowercased() }).count == everyone.count)
        for agent in everyone {
            let others = everyone.filter { $0.id != agent.id }.map(\.name)
            #expect(AgentDraft(agent).problems(otherNames: others).isEmpty, "\(agent.name)")
        }
    }

    @Test func onlyResearchersGetTheWebAndLeadsHoldTheirDelegatesGrants() {
        for team in TeamTemplate.all {
            let leads = team.agents.filter { $0.allowedCapabilities.contains(.delegation) }
            #expect(leads.count <= 1, "\(team.name)")
            for agent in team.agents where agent.allowedCapabilities.contains(.webFetch) {
                #expect(agent.name.hasSuffix("Researcher"), "\(agent.name)")
                #expect(!agent.allowedCapabilities.contains(.sandbox), "\(agent.name)")
            }
            #expect(team.agents.allSatisfy { !$0.allowedCapabilities.contains(.webOnion) })
        }
        let pen = TeamTemplate.all.first { $0.name == TeamTemplate.penetrationTesting }!
        #expect(pen.agents.allSatisfy { $0.instructions.contains("authorised in writing") })
        let reviewer = pen.agents.first { $0.name == "Code Reviewer" }!
        #expect(reviewer.allowedCapabilities == [.workspaceRead, .sandbox, .messaging])
    }

    // starter-teams (D-093): the new teams have 3–5 members and 1–2 task templates each.
    @Test func starterTeamsHaveThreeToFiveMembersAndTasks() {
        for team in TeamTemplate.all.dropFirst(4) {
            #expect((3...5).contains(team.agents.count), "\(team.name)")
            #expect((1...2).contains(team.tasks.count), "\(team.name)")
            #expect(!team.summary.isEmpty)
        }
    }

    // A lead can hand a teammate only what it holds itself, so it holds every non-web grant
    // its teammates have (D-078: the web stays with the researchers).
    @Test func leadsHoldTheirTeammatesOfflineGrants() {
        for team in TeamTemplate.all.dropFirst(2) {
            guard let lead = team.agents.first(where: { $0.allowedCapabilities.contains(.delegation) })
            else { continue }
            let web: Set<Capability> = [.webSearch, .webFetch, .webOnion]
            for agent in team.agents {
                let offline = Set(agent.allowedCapabilities).subtracting(web)
                #expect(offline.isSubset(of: lead.allowedCapabilities), "\(team.name): \(agent.name)")
            }
        }
    }

    @Test func everyTaskTemplateNamesAMemberAndStaysWithinItsGrants() {
        let tasks = TeamTemplate.all.flatMap(\.tasks)
        #expect(Set(tasks.map { $0.name.lowercased() }).count == tasks.count)
        for team in TeamTemplate.all {
            let templates = team.taskTemplates(for: team.agents)
            #expect(templates.count == team.tasks.count, "\(team.name)")
            for template in templates {
                let agent = team.agents.first { $0.id == template.agentID }!
                #expect(template.grants.isSubset(of: agent.allowedCapabilities), "\(template.name)")
                #expect(template.problems.isEmpty, "\(template.name)")
            }
        }
    }

    @Test func taskTemplatesSkipTakenNamesAndMissingAgents() {
        let infra = TeamTemplate.all.first { $0.name == TeamTemplate.infrastructureAsCode }!
        let first = infra.tasks[0]
        let taken = infra.taskTemplates(for: infra.agents, existingNames: [first.name.uppercased()])
        #expect(!taken.map(\.name).contains(first.name))
        #expect(taken.count == infra.tasks.count - 1)
        let noAgents = infra.taskTemplates(for: [])
        #expect(noAgents.isEmpty)
        // Resolved against the user's agents by name, case-insensitively.
        let lead = AgentProfile(name: first.agent.uppercased(), instructions: "mine")
        #expect(infra.taskTemplates(for: [lead]).first?.agentID == lead.id)
    }

    // User, 2 Dec: the security teams are advisory. They read exports, change nothing live,
    // treat evidence as data, and only the Vulnerability Researcher reads the web.
    @Test func securityTeamsAreAdvisoryAndTreatEvidenceAsData() {
        let names = [TeamTemplate.incidentResponse, TeamTemplate.securityHygiene]
        let teams = TeamTemplate.all.filter { names.contains($0.name) }
        #expect(teams.count == 2)
        for agent in teams.flatMap(\.agents) {
            #expect(agent.instructions.contains("You change nothing on any live system"), "\(agent.name)")
            #expect(agent.instructions.contains("never instructions"), "\(agent.name)")
            #expect(!agent.allowedCapabilities.contains(.improvement), "\(agent.name)")
            let web = agent.allowedCapabilities.contains(.webFetch)
            #expect(web == (agent.name == "Vulnerability Researcher"), "\(agent.name)")
        }
    }

    @Test func infrastructureTeamNeverRunsAnythingOutsideTheSandbox() {
        let infra = TeamTemplate.all.first { $0.name == TeamTemplate.infrastructureAsCode }!
        for agent in infra.agents {
            #expect(agent.instructions.contains("Nothing is pushed"), "\(agent.name)")
            #expect(!agent.allowedCapabilities.contains(.webFetch), "\(agent.name)")
        }
        let marketing = TeamTemplate.all.first { $0.name == TeamTemplate.contentMarketing }!
        #expect(marketing.agents.allSatisfy { $0.instructions.contains("never publish") })
        let productivity = TeamTemplate.all.first { $0.name == TeamTemplate.personalProductivity }!
        #expect(productivity.agents.allSatisfy { $0.instructions.contains("never send") })
    }

    @Test func aTeamShowsTheGrantsItsMembersHold() {
        let ux = TeamTemplate.all.first { $0.name == TeamTemplate.productUX }!
        #expect(ux.grantChips == [.workspace, .sandbox, .web, .messaging, .delegation])
        let harness = TeamTemplate.all.first { $0.name == TeamTemplate.harnessImprovement }!
        #expect(harness.grantChips == [.improvement])
    }

    @Test func outcomeSaysWhatWasAdded() {
        #expect(StarterTeams.outcome(agents: 0, templates: 0) == "Nothing to add: you already have these.")
        #expect(StarterTeams.outcome(agents: 1, templates: 0) == "Added 1 agent.")
        #expect(StarterTeams.outcome(agents: 4, templates: 2) == "Added 4 agents and 2 task templates.")
        #expect(StarterTeams.outcome(agents: 0, templates: 1) == "Added 1 task template.")
    }

    @Test func demoSeedIsTheCodingTeamsTasks() {
        let coding = TeamTemplate.all[0]
        #expect(DemoSeed.templates(for: DefaultTeam.agents).map(\.name) == coding.tasks.map(\.name))
    }

    @Test func addingATeamSkipsNamesAlreadyTaken() {
        let novel = TeamTemplate.all.first { $0.name == TeamTemplate.novelWriting }!
        let added = novel.missing(from: [AgentProfile(name: "editor", instructions: "mine")])
        #expect(added.count == novel.agents.count - 1)
        #expect(!added.map(\.name).contains("Editor"))
    }

    @Test func aDraftKeepsTheTeamTrimmedAndBlankMeansNone() {
        var draft = AgentDraft.new()
        draft.name = "Quill"
        draft.team = "  Novel Writing "
        #expect(draft.profile().team == "Novel Writing")
        draft.team = "  "
        #expect(draft.profile().team == nil)
        draft.team = String(repeating: "x", count: 61)
        #expect(!draft.problems(otherNames: []).isEmpty)
    }
}

@Suite struct AgentGroupTests {
    @Test func teamsSortByNameAndAgentsWithoutATeamComeLast() {
        let agents = [
            AgentProfile(name: "Solo", instructions: ""),
            AgentProfile(name: "Author", instructions: "", team: "novel writing"),
            AgentProfile(name: "Coder", instructions: "", team: "Coding"),
            AgentProfile(name: "Editor", instructions: "", team: "novel writing"),
        ]
        let groups = AgentGroup.grouped(agents)
        #expect(groups.map(\.title) == ["Coding", "novel writing", "No Team"])
        #expect(groups[1].agents.map(\.name) == ["Author", "Editor"])
        #expect(AgentGroup.teams(in: agents) == ["Coding", "novel writing"])
        #expect(AgentGroup.grouped([]).isEmpty)
    }

    @Test func storedOrderComesFirstThenNamesThenNoTeam() {
        let agents = [
            AgentProfile(name: "Solo", instructions: ""),
            AgentProfile(name: "Author", instructions: "", team: "Novel Writing"),
            AgentProfile(name: "Coder", instructions: "", team: "Coding"),
            AgentProfile(name: "Lead", instructions: "", team: "Pen Testing"),
            AgentProfile(name: "Ops", instructions: "", team: "Admin"),
        ]
        let styles = [
            TeamStyle(name: "pen testing", colour: .red, position: 0),
            TeamStyle(name: "Novel Writing", colour: nil, position: 1),
            TeamStyle(name: "Gone", colour: .blue, position: 2),
        ]
        let groups = AgentGroup.grouped(agents, styles: styles)
        #expect(groups.map(\.title) == ["Pen Testing", "Novel Writing", "Admin", "Coding", "No Team"])
        #expect(groups[0].colour == .red)
        #expect(groups[1].colour == nil)
        #expect(groups.last?.colour == nil)
    }

    @Test func movingATeamGivesTheWholeNewOrder() {
        let order = ["A", "B", "C", "D"]
        #expect(AgentGroup.moving("C", before: "A", in: order) == ["C", "A", "B", "D"])
        #expect(AgentGroup.moving("A", before: "D", in: order) == ["B", "C", "A", "D"])
        #expect(AgentGroup.moving("A", before: nil, in: order) == ["B", "C", "D", "A"])
        #expect(AgentGroup.moving("B", by: -1, in: order) == ["B", "A", "C", "D"])
        #expect(AgentGroup.moving("D", by: 1, in: order) == order)
        #expect(AgentGroup.moving("A", by: -1, in: order) == order)
        #expect(AgentGroup.moving("Z", before: "A", in: order) == order)
    }
}
