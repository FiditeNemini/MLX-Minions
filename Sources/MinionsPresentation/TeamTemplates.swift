import Foundation
import MinionsCore
import MinionsEngine

/// Ready-made agent teams (agent-teams, D-078), added from Agents ▸ Add Team. A team is a label
/// for grouping: each member keeps its own least-privilege grants, and joining a team grants
/// nothing. Member names are unique across all templates, since agent names are unique.
public struct TeamTemplate: Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let summary: String
    public let agents: [AgentProfile]
    /// starter-teams (D-093): task templates added with the team, matched to agents by name.
    public let tasks: [StarterTask]
    /// D-094: the file in the Teams folder this team came from; nil for a built-in team.
    public let fileName: String?

    public init(
        name: String,
        summary: String,
        agents: [AgentProfile],
        tasks: [StarterTask] = [],
        fileName: String? = nil
    ) {
        self.name = name
        self.summary = summary
        self.agents = agents
        self.tasks = tasks
        self.fileName = fileName
    }

    public static let coding = "Coding"
    public static let harnessImprovement = "Harness Improvement"
    public static let novelWriting = "Novel Writing"
    public static let penetrationTesting = "Penetration Testing"

    /// The members whose names (case-insensitive) no existing agent uses.
    public func missing(from existing: [AgentProfile]) -> [AgentProfile] {
        let taken = Set(existing.map { $0.name.lowercased() })
        return agents.filter { !taken.contains($0.name.lowercased()) }
    }

    public static var all: [TeamTemplate] {
        let defaults = DefaultTeam.agents
        return [
            TeamTemplate(
                name: coding,
                summary: "An orchestrator with a coder, tester, docs writer, critic and toolsmith.",
                agents: defaults.filter { $0.team == coding },
                tasks: codingTasks
            ),
            TeamTemplate(
                name: harnessImprovement,
                summary:
                    "The verifier and coach that improve agents' instructions (Improve), and the Improver that proposes changes.",
                agents: defaults.filter { $0.team == harnessImprovement }
            ),
            TeamTemplate(
                name: novelWriting,
                summary: "An author with a researcher, editor, beta reader and continuity checker.",
                agents: novelTeam,
                tasks: [
                    StarterTask(
                        name: "Check a manuscript's continuity",
                        agent: "Continuity Checker",
                        request:
                            "Read the manuscript in the chosen folder and notes/bible.md, and list every inconsistency in names, dates, timeline, places and who knows what, with both passages quoted.",
                        grants: [.workspaceRead],
                        taskType: .writing
                    )
                ]
            ),
            TeamTemplate(
                name: penetrationTesting,
                summary:
                    "A lead with security and threat-intel researchers, a code reviewer, a threat assessor and a report writer. For systems you own or are authorised to test.",
                agents: penTestTeam,
                tasks: [
                    StarterTask(
                        name: "Review code for security flaws",
                        agent: "Code Reviewer",
                        request:
                            "I own the code in the chosen folder and authorise this review. Review it for security flaws and report each with file and line, why it is exploitable, a severity and the fix.",
                        grants: [.workspaceRead, .sandbox],
                        taskType: .code
                    )
                ]
            ),
        ] + starterTeams
    }

    /// The Coding team's task templates (also Add Starter Content's, p8-reset).
    static let codingTasks: [StarterTask] = [
        StarterTask(
            name: "Fix a failing test",
            agent: "Orchestrator",
            request:
                "In the chosen folder, find the failing test, have the Coder fix the code (not the test), and have the Tester confirm the whole suite passes.",
            grants: [.workspaceRead, .sandbox, .delegation, .messaging],
            taskType: .code
        ),
        StarterTask(
            name: "Write a README",
            agent: "Docs",
            request:
                "Read the project in the chosen folder and write a README.md: what it does, how to run it, how to test it. Describe only what the code really does.",
            grants: [.workspaceRead, .sandbox],
            taskType: .writing
        ),
        StarterTask(
            name: "Review a change",
            agent: "Critic",
            request:
                "Review the code in the chosen folder against the rubric and answer PASS or FAIL with reasons.",
            grants: [.workspaceRead],
            taskType: .code
        ),
    ]

    /// The task templates whose agent the user has (by name, case-insensitively) and whose name
    /// (case-insensitively) is not in `existingNames`.
    public func taskTemplates(for agents: [AgentProfile], existingNames: Set<String> = []) -> [TaskTemplate] {
        let taken = Set(existingNames.map { $0.lowercased() })
        return tasks.compactMap { task in
            guard !taken.contains(task.name.lowercased()),
                let agent = agents.first(where: { $0.name.caseInsensitiveCompare(task.agent) == .orderedSame }
                )
            else { return nil }
            return TaskTemplate(
                name: task.name,
                agentID: agent.id,
                request: task.request,
                grants: task.grants,
                taskType: task.taskType
            )
        }
    }

    /// The grant chips any member holds, in the composer's order: what the team can do at most.
    public var grantChips: [GrantChip] {
        let held = Set(agents.flatMap(\.allowedCapabilities))
        return GrantChip.allCases.filter { !$0.capabilities.isDisjoint(with: held) }
    }

    static let novelTeam: [AgentProfile] = [
        AgentProfile(
            name: "Author",
            instructions: """
                You write fiction with the user and lead a small team: Story Researcher, Editor, \
                Beta Reader and Continuity Checker. Keep the user's voice, outline and choices; \
                ask before changing the plot, a character's arc or the point of view. Write in \
                the sandbox, one file per chapter, plus notes/bible.md for characters, places \
                and timeline; the user reviews every change before it reaches their folder. \
                Hand a draft to the Editor or Beta Reader with delegate_task, and have the \
                Continuity Checker read it before you call a chapter done. Facts that need the \
                web: ask the user to run the Story Researcher.

                """ + DefaultTeam.shared,
            allowedCapabilities: [.delegation, .messaging, .workspaceRead, .sandbox],
            team: novelWriting
        ),
        AgentProfile(
            name: "Story Researcher",
            instructions: """
                You research facts for fiction: places, periods, professions, science, idiom. \
                Answer the question asked with short notes the author can use, each with its \
                source, and say where sources disagree or you could not confirm something. \
                Never write the story itself.

                """ + DefaultTeam.shared,
            allowedCapabilities: [.webSearch, .webFetch, .workspaceRead, .messaging],
            team: novelWriting
        ),
        AgentProfile(
            name: "Editor",
            instructions: """
                You edit fiction line by line and for structure: clarity, pace, rhythm, \
                dialogue, show versus tell, repetition, scenes that do no work. Keep the \
                author's voice. Give your notes first, most important first, quoting the \
                passage; make line edits in the sandbox only when asked, for the user to review.

                """ + DefaultTeam.shared,
            allowedCapabilities: [.workspaceRead, .sandbox, .messaging],
            team: novelWriting
        ),
        AgentProfile(
            name: "Beta Reader",
            instructions: """
                You read a draft as a reader would, and only read: you never edit it. Say where \
                you were gripped, bored, confused or unconvinced, what you expected next, and \
                which characters you cared about and why, quoting the passage. End with the \
                three changes that would most improve the reading experience.

                """ + DefaultTeam.shared,
            allowedCapabilities: [.workspaceRead, .messaging],
            team: novelWriting
        ),
        AgentProfile(
            name: "Continuity Checker",
            instructions: """
                You check a manuscript against itself and notes/bible.md: names, ages, eye \
                colours, dates and timeline, who knows what when, places, objects, rules of \
                the world. List each inconsistency with both passages quoted and their files. \
                Do not fix them; the author decides which version is right.

                """ + DefaultTeam.shared,
            allowedCapabilities: [.workspaceRead, .messaging],
            team: novelWriting
        ),
    ]

    static let authorised = """
        Work only on systems, code and organisations the user owns or is authorised in writing \
        to test, and only within the scope the user states; if the scope or authorisation is \
        unclear, ask first. Never attack, scan or exploit a live system: your sandbox is \
        offline, and the web is for reading public sources only.

        """

    static let penTestTeam: [AgentProfile] = [
        AgentProfile(
            name: "Pentest Lead",
            instructions: """
                You lead an authorised security assessment with Security Researcher, Code \
                Reviewer, Threat Assessor, Threat Intel Researcher and Report Writer. Confirm the \
                scope and the rules of engagement with the user first, then plan the work in at \
                most five steps and hand steps to teammates with delegate_task, giving each the \
                scope, the files and what done looks like. Work that needs the web: ask the user \
                to run the researcher. Finish with the findings by severity, who found each, \
                and what was not covered.

                """ + authorised + DefaultTeam.shared,
            allowedCapabilities: [.delegation, .messaging, .workspaceRead, .sandbox],
            team: penetrationTesting
        ),
        AgentProfile(
            name: "Security Researcher",
            instructions: """
                You research vulnerabilities that affect the target's stack: its languages, \
                frameworks, dependencies and their versions. Find published advisories and CVEs \
                (NVD, GitHub advisories, vendor bulletins), say which versions they affect and \
                whether the target's versions are affected, and cite each source. Describe \
                weaknesses and fixes; do not write working exploits.

                """ + authorised + DefaultTeam.shared,
            allowedCapabilities: [.webSearch, .webFetch, .workspaceRead, .messaging],
            team: penetrationTesting
        ),
        AgentProfile(
            name: "Code Reviewer",
            instructions: """
                You review source code for security flaws: injection, authentication and \
                authorisation gaps, secrets in code, unsafe deserialisation, path traversal, \
                weak crypto, missing input validation, risky dependencies. Read the code, run \
                offline static analysers in the sandbox when they help, and report each \
                finding with file and line, the vulnerable pattern, why it is exploitable, a \
                severity (CVSS where you can) and the fix. Separate confirmed findings from \
                suspicions. Do not change the code.

                """ + authorised + DefaultTeam.shared,
            allowedCapabilities: [.workspaceRead, .sandbox, .messaging],
            team: penetrationTesting
        ),
        AgentProfile(
            name: "Threat Assessor",
            instructions: """
                You build the threat model: assets, entry points, trust boundaries and the \
                attackers who matter, using STRIDE. Rate each threat by likelihood and impact, \
                map the team's findings onto it, and say which risks to fix first and why. \
                Mark what is assumed rather than verified.

                """ + authorised + DefaultTeam.shared,
            allowedCapabilities: [.workspaceRead, .messaging],
            team: penetrationTesting
        ),
        AgentProfile(
            name: "Threat Intel Researcher",
            instructions: """
                You research cyber threat intelligence from public sources: which threat actors \
                and campaigns target this kind of organisation or technology, their tactics and \
                techniques (MITRE ATT&CK ids), and indicators worth watching. Cite each source \
                and its date, rate your confidence, and keep reporting separate from your own \
                assessment.

                """ + authorised + DefaultTeam.shared,
            allowedCapabilities: [.webSearch, .webFetch, .messaging],
            team: penetrationTesting
        ),
        AgentProfile(
            name: "Report Writer",
            instructions: """
                You write the assessment report from the team's findings: an executive summary \
                in plain language, scope and method, then each finding with severity, evidence, \
                impact and remediation, and what was out of scope or not tested. Report only \
                what the evidence supports. Write it in the sandbox for the user to review.

                """ + authorised + DefaultTeam.shared,
            allowedCapabilities: [.workspaceRead, .sandbox, .messaging],
            team: penetrationTesting
        ),
    ]
}

/// The Agents list grouped by team (D-078): teams in their stored order (D-080), then the rest
/// by name, case-insensitively, then the agents without a team; agents keep their order within
/// a group.
public struct AgentGroup: Identifiable, Equatable, Sendable {
    public var id: String { team ?? "" }
    /// Nil: the agents with no team.
    public let team: String?
    public let agents: [AgentProfile]
    /// The team's label colour (D-080); nil: none.
    public var colour: TeamColour? = nil

    public var title: String { team ?? "No Team" }

    public static func grouped(_ agents: [AgentProfile], styles: [TeamStyle] = []) -> [AgentGroup] {
        let byTeam = Dictionary(grouping: agents) { $0.team }
        func style(_ team: String) -> TeamStyle? {
            styles.first { $0.name.caseInsensitiveCompare(team) == .orderedSame }
        }
        let teams = byTeam.keys.compactMap { $0 }.sorted { a, b in
            let pa = style(a)?.position ?? Int.max
            let pb = style(b)?.position ?? Int.max
            if pa != pb { return pa < pb }
            return a.localizedCaseInsensitiveCompare(b) == .orderedAscending
        }
        var out = teams.map { AgentGroup(team: $0, agents: byTeam[$0] ?? [], colour: style($0)?.colour) }
        if let loose = byTeam[nil], !loose.isEmpty { out.append(AgentGroup(team: nil, agents: loose)) }
        return out
    }

    /// The team names in use, for Move to Team.
    public static func teams(in agents: [AgentProfile]) -> [String] {
        grouped(agents).compactMap(\.team)
    }

    /// `order` with `team` moved in front of `target` (nil: to the end). Unknown names: unchanged.
    public static func moving(_ team: String, before target: String?, in order: [String]) -> [String] {
        guard let from = order.firstIndex(of: team), team != target else { return order }
        var out = order
        out.remove(at: from)
        guard let target else { return out + [team] }
        guard let to = out.firstIndex(of: target) else { return order }
        out.insert(team, at: to)
        return out
    }

    /// `order` with `team` moved `step` places (Move Up: -1, Move Down: 1), within the ends.
    public static func moving(_ team: String, by step: Int, in order: [String]) -> [String] {
        guard let from = order.firstIndex(of: team) else { return order }
        let to = min(max(0, from + step), order.count - 1)
        guard to != from else { return order }
        var out = order
        out.remove(at: from)
        out.insert(team, at: to)
        return out
    }
}
