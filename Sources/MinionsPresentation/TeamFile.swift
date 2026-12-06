import Foundation
import MinionsCore
import MinionsEngine

/// starter-teams part 3 (D-094): a team as a JSON file, to share with a teammate. Like a theme
/// file, it is untrusted input: decoded strictly (unknown keys refused), size-limited, and every
/// agent and task template checked as if the user had typed it. Only names, instructions,
/// grants and task templates travel; models, skills, toolsets and ids are this Mac's.
public enum TeamFile {
    public static let format = 1
    public static let maxBytes = 256 * 1024
    public static let maxAgents = 12
    public static let maxTasks = 12

    public struct Problem: Error, Equatable, Sendable, CustomStringConvertible {
        public let description: String
        init(_ description: String) { self.description = description }
    }

    static let topKeys: Set<String> = ["format", "name", "summary", "agents", "tasks"]
    static let agentKeys: Set<String> = ["name", "instructions", "grants"]
    static let taskKeys: Set<String> = ["name", "agent", "request", "grants", "taskType"]

    public static func decode(_ data: Data, fileName: String? = nil) throws(Problem) -> TeamTemplate {
        guard data.count <= maxBytes else { throw Problem("the file is over 256 KiB") }
        guard let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Problem("it isn't a JSON object")
        }
        try refuseUnknown(top, allowed: topKeys, in: "the team")
        guard let format = top["format"] as? Int, format == Self.format else {
            throw Problem("the format must be \(Self.format)")
        }
        let name = try string(top["name"], "name")
        do { _ = try AgentTeam.normalize(name) } catch {
            throw Problem("the name: \(error.localizedDescription)")
        }
        let summary = (top["summary"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard summary.utf8.count <= 1000 else { throw Problem("the summary is too long") }

        guard let rawAgents = top["agents"] as? [[String: Any]], !rawAgents.isEmpty else {
            throw Problem("a team needs at least one agent")
        }
        guard rawAgents.count <= maxAgents else { throw Problem("a team has at most \(maxAgents) agents") }
        var agents: [AgentProfile] = []
        for raw in rawAgents {
            try refuseUnknown(raw, allowed: agentKeys, in: "an agent")
            let agent = AgentProfile(
                name: try string(raw["name"], "agent's name"),
                instructions: try string(raw["instructions"], "agent's instructions"),
                allowedCapabilities: try grants(raw["grants"]),
                team: name
            )
            let problems = AgentDraft(agent).problems(otherNames: agents.map(\.name))
            if let first = problems.first { throw Problem("\(agent.name): \(first)") }
            agents.append(agent)
        }

        let rawTasks = top["tasks"] as? [[String: Any]] ?? []
        guard top["tasks"] == nil || top["tasks"] is [[String: Any]] else {
            throw Problem("tasks must be a list")
        }
        guard rawTasks.count <= maxTasks else {
            throw Problem("a team has at most \(maxTasks) task templates")
        }
        var tasks: [StarterTask] = []
        for raw in rawTasks {
            try refuseUnknown(raw, allowed: taskKeys, in: "a task template")
            let typeName = raw["taskType"] as? String ?? TaskType.general.rawValue
            guard let type = TaskType(rawValue: typeName) else {
                throw Problem("unknown task type \(typeName)")
            }
            let task = StarterTask(
                name: try string(raw["name"], "task template's name"),
                agent: try string(raw["agent"], "task template's agent"),
                request: try string(raw["request"], "task template's request", trim: false),
                grants: try grants(raw["grants"]),
                taskType: type
            )
            guard
                let agent = agents.first(where: { $0.name.caseInsensitiveCompare(task.agent) == .orderedSame }
                )
            else { throw Problem("\(task.name): no agent called \(task.agent) in this team") }
            guard task.grants.isSubset(of: agent.allowedCapabilities) else {
                throw Problem("\(task.name): asks for more than \(agent.name) is allowed")
            }
            guard !tasks.contains(where: { $0.name.caseInsensitiveCompare(task.name) == .orderedSame }) else {
                throw Problem("two task templates are called \(task.name)")
            }
            let template = TaskTemplate(
                name: task.name,
                agentID: agent.id,
                request: task.request,
                grants: task.grants,
                taskType: type
            )
            if let first = template.problems.first { throw Problem("\(task.name): \(first)") }
            tasks.append(task)
        }
        return TeamTemplate(name: name, summary: summary, agents: agents, tasks: tasks, fileName: fileName)
    }

    public static func encode(_ team: TeamTemplate) -> Data {
        let object: [String: Any] = [
            "format": format,
            "name": team.name,
            "summary": team.summary,
            "agents": team.agents.map { agent in
                [
                    "name": agent.name,
                    "instructions": agent.instructions,
                    "grants": sorted(agent.allowedCapabilities),
                ] as [String: Any]
            },
            "tasks": team.tasks.map { task in
                [
                    "name": task.name,
                    "agent": task.agent,
                    "request": task.request,
                    "grants": sorted(task.grants),
                    "taskType": task.taskType.rawValue,
                ] as [String: Any]
            },
        ]
        // Sorted keys and pretty printing: files diff cleanly when a teammate edits one.
        return (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]))
            ?? Data()
    }

    /// The user's agents in `team` (case-insensitively) and the task templates that use them.
    public static func team(named team: String, agents: [AgentProfile], templates: [TaskTemplate])
        -> TeamTemplate
    {
        let members = agents.filter { $0.team?.caseInsensitiveCompare(team) == .orderedSame }
        let tasks = templates.compactMap { template -> StarterTask? in
            guard let agent = members.first(where: { $0.id == template.agentID }) else { return nil }
            return StarterTask(
                name: template.name,
                agent: agent.name,
                request: template.request,
                grants: template.grants.intersection(agent.allowedCapabilities),
                taskType: template.taskType
            )
        }
        return TeamTemplate(
            name: team,
            summary: "",
            agents: members.map {
                AgentProfile(
                    name: $0.name,
                    instructions: $0.instructions,
                    allowedCapabilities: $0.allowedCapabilities,
                    team: team
                )
            },
            tasks: tasks
        )
    }

    /// A file name for a team: its name with path characters replaced.
    public static func fileName(for team: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:")
        let safe = team.unicodeScalars.map { bad.contains($0) ? "-" : String($0) }.joined()
        return safe.trimmingCharacters(in: .whitespaces) + ".json"
    }

    private static func sorted(_ grants: Set<Capability>) -> [String] {
        Capability.allCases.filter { grants.contains($0) }.map(\.rawValue)
    }

    private static func refuseUnknown(_ dict: [String: Any], allowed: Set<String>, in place: String)
        throws(Problem)
    {
        if let key = dict.keys.sorted().first(where: { !allowed.contains($0) }) {
            throw Problem("unknown key \"\(key)\" in \(place)")
        }
    }

    private static func string(_ any: Any?, _ what: String, trim: Bool = true) throws(Problem) -> String {
        guard let raw = any as? String else { throw Problem("the \(what) is missing") }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Problem("the \(what) is missing") }
        // A request keeps its trailing space: the user types after "…: ".
        return trim ? text : raw
    }

    private static func grants(_ any: Any?) throws(Problem) -> Set<Capability> {
        guard let names = any as? [String] else {
            if any == nil { return [] }
            throw Problem("grants must be a list of names")
        }
        var out: Set<Capability> = []
        for name in names {
            guard let capability = Capability(rawValue: name) else { throw Problem("unknown grant \(name)") }
            out.insert(capability)
        }
        return out
    }
}

/// The built-in teams plus the user's `<data>/Teams/*.json` (read-only built-ins, D-094).
public struct TeamCatalog: Sendable {
    public struct LoadProblem: Sendable, Equatable {
        public let fileName: String
        public let message: String
    }

    public static let maxUserFiles = 200
    public static let empty = TeamCatalog(userTeams: [], problems: [])
    public let userTeams: [TeamTemplate]
    public let problems: [LoadProblem]

    public var all: [TeamTemplate] { TeamTemplate.all + userTeams }

    public static func load(userFolder folder: URL?) -> TeamCatalog {
        guard let folder,
            let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
        else { return TeamCatalog(userTeams: [], problems: []) }
        var teams: [TeamTemplate] = []
        var problems: [LoadProblem] = []
        var taken = Set(TeamTemplate.all.map { $0.name.lowercased() })
        let builtIn = taken
        for name in names.filter({ $0.lowercased().hasSuffix(".json") }).sorted().prefix(maxUserFiles) {
            let url = folder.appendingPathComponent(name)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            guard size <= TeamFile.maxBytes, let data = try? Data(contentsOf: url) else {
                problems.append(LoadProblem(fileName: name, message: "It can't be read or is over 256 KiB."))
                continue
            }
            do {
                let team = try TeamFile.decode(data, fileName: name)
                let key = team.name.lowercased()
                if builtIn.contains(key) {
                    problems.append(
                        LoadProblem(fileName: name, message: "A built-in team is called \(team.name).")
                    )
                } else if taken.contains(key) {
                    problems.append(
                        LoadProblem(fileName: name, message: "Another file has a team called \(team.name).")
                    )
                } else {
                    taken.insert(key)
                    teams.append(team)
                }
            } catch {
                problems.append(LoadProblem(fileName: name, message: "Not loaded: \(error.description)."))
            }
        }
        return TeamCatalog(userTeams: teams, problems: problems)
    }
}
