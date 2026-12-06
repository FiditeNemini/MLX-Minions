import Foundation
import MinionsCore
import MinionsEngine
import Testing

@testable import MinionsPresentation

// starter-teams part 3 (D-094): team files in <data>/Teams/*.json, like themes. A teammate's file
// is untrusted input: decoded strictly, size-limited, every agent and task validated.
@Suite struct TeamFileTests {
    private func json(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    private var valid: [String: Any] {
        [
            "format": 1,
            "name": "Grant Writing",
            "summary": "A lead and a writer for grant applications.",
            "agents": [
                [
                    "name": "Grant Lead", "instructions": "You lead grant applications.",
                    "grants": ["delegation", "messaging", "workspaceRead", "sandbox"],
                ],
                [
                    "name": "Grant Writer", "instructions": "You write drafts.",
                    "grants": ["workspaceRead", "sandbox"],
                ],
            ],
            "tasks": [
                [
                    "name": "Draft an application", "agent": "Grant Writer",
                    "request": "Draft the application in the chosen folder.",
                    "grants": ["workspaceRead", "sandbox"], "taskType": "writing",
                ]
            ],
        ]
    }

    @Test func aValidFileBecomesATeamWhoseMembersCarryItsName() throws {
        let team = try TeamFile.decode(json(valid))
        #expect(team.name == "Grant Writing")
        #expect(team.agents.map(\.name) == ["Grant Lead", "Grant Writer"])
        #expect(team.agents.allSatisfy { $0.team == "Grant Writing" })
        #expect(team.agents[1].allowedCapabilities == [.workspaceRead, .sandbox])
        #expect(team.tasks.first?.taskType == .writing)
        #expect(team.taskTemplates(for: team.agents).count == 1)
    }

    @Test func encodeThenDecodeKeepsTheTeam() throws {
        for builtIn in TeamTemplate.all {
            let back = try TeamFile.decode(TeamFile.encode(builtIn))
            #expect(back.name == builtIn.name)
            #expect(back.agents.map(\.name) == builtIn.agents.map(\.name))
            #expect(back.agents.map(\.instructions) == builtIn.agents.map(\.instructions))
            #expect(back.agents.map(\.allowedCapabilities) == builtIn.agents.map(\.allowedCapabilities))
            #expect(back.tasks == builtIn.tasks)
        }
    }

    @Test func badFilesAreRefusedWithAReason() {
        func refused(_ change: (inout [String: Any]) -> Void, _ expected: String) {
            var object = valid
            change(&object)
            #expect(throws: TeamFile.Problem.self) { try TeamFile.decode(json(object)) }
            do { _ = try TeamFile.decode(json(object)) } catch {
                #expect(error.description.contains(expected), "\(error.description)")
            }
        }
        refused({ $0["format"] = 2 }, "format")
        refused({ $0["colour"] = "red" }, "colour")
        refused({ $0["name"] = " " }, "name")
        refused({ $0["agents"] = [] as [Any] }, "agent")
        refused(
            { o in
                var agents = o["agents"] as! [[String: Any]]
                agents[1]["grants"] = ["root"]
                o["agents"] = agents
            },
            "root"
        )
        refused(
            { o in
                var agents = o["agents"] as! [[String: Any]]
                agents[1]["name"] = "grant lead"
                o["agents"] = agents
            },
            "Grant Lead"
        )
        refused(
            { o in
                var tasks = o["tasks"] as! [[String: Any]]
                tasks[0]["agent"] = "Nobody"
                o["tasks"] = tasks
            },
            "Nobody"
        )
        refused(
            { o in
                var tasks = o["tasks"] as! [[String: Any]]
                tasks[0]["grants"] = ["webFetch"]
                o["tasks"] = tasks
            },
            "Grant Writer"
        )
        #expect(throws: TeamFile.Problem.self) { try TeamFile.decode(Data("not json".utf8)) }
        #expect(throws: TeamFile.Problem.self) {
            try TeamFile.decode(Data(repeating: 0x20, count: TeamFile.maxBytes + 1))
        }
    }

    @Test func exportTakesATeamsAgentsAndTheirTemplates() throws {
        let lead = AgentProfile(
            name: "Lead",
            instructions: "Lead.",
            allowedCapabilities: [.delegation, .workspaceRead],
            model: "my-model",
            team: "Mine"
        )
        let other = AgentProfile(name: "Elsewhere", instructions: "x", team: "Other")
        let template = TaskTemplate(
            name: "Plan",
            agentID: lead.id,
            request: "Plan it.",
            grants: [.workspaceRead],
            taskType: .general
        )
        let stray = TaskTemplate(
            name: "Stray",
            agentID: other.id,
            request: "x",
            grants: [],
            taskType: .general
        )
        let team = TeamFile.team(named: "Mine", agents: [lead, other], templates: [template, stray])
        #expect(team.agents.map(\.name) == ["Lead"])
        #expect(team.tasks.map(\.name) == ["Plan"])
        let back = try TeamFile.decode(TeamFile.encode(team))
        // The model is this Mac's: it isn't exported.
        #expect(back.agents[0].model == nil)
        #expect(TeamFile.fileName(for: "Infrastructure as Code") == "Infrastructure as Code.json")
        #expect(TeamFile.fileName(for: "a/b:c") == "a-b-c.json")
    }

    @Test func theCatalogLoadsTheFolderAndReportsProblems() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try json(valid).write(to: folder.appendingPathComponent("grants.json"))
        try Data("{}".utf8).write(to: folder.appendingPathComponent("broken.json"))
        var clash = valid
        clash["name"] = "data analysis"
        try json(clash).write(to: folder.appendingPathComponent("clash.json"))
        try Data("ignored".utf8).write(to: folder.appendingPathComponent("notes.txt"))

        let catalog = TeamCatalog.load(userFolder: folder)
        #expect(catalog.userTeams.map(\.name) == ["Grant Writing"])
        #expect(catalog.userTeams.first?.fileName == "grants.json")
        #expect(catalog.problems.map(\.fileName).sorted() == ["broken.json", "clash.json"])
        #expect(catalog.problems.first { $0.fileName == "clash.json" }!.message.contains("built-in"))
        #expect(catalog.all.count == TeamTemplate.all.count + 1)
        #expect(TeamCatalog.load(userFolder: nil).userTeams.isEmpty)
    }
}
