import Foundation
import MinionsCore

// p9-import (OP-010, D-051): bring a Minions (Tauri) user's agents, templates, schedules and task
// history across. The source is Minions' own JSON bodies, read from a copy of its database
// (never opened in place). Everything is additive and safe to run again: agents are matched by
// name, templates and schedules by name, history by Minions' task id. Nothing gains a grant:
// imported agents may be given nothing until the user says so on the Agents page, imported
// schedules start paused, and history is kept read-only (it is never replayed as tasks, ST-009).

/// Minions' rows, as stored (JSON bodies).
public struct MinionsSource: Sendable {
    public var agents: [Data]
    public var templates: [Data]
    public var schedules: [Data]
    public var tasks: [Data]

    public init(agents: [Data] = [], templates: [Data] = [], schedules: [Data] = [], tasks: [Data] = []) {
        self.agents = agents
        self.templates = templates
        self.schedules = schedules
        self.tasks = tasks
    }
}

/// A finished Minions task, kept for reading.
public struct ImportedTask: Codable, Hashable, Identifiable, Sendable {
    /// Minions' task id.
    public var id: String
    public var title: String
    public var prompt: String
    public var output: String
    /// Minions' status (completed, failed, cancelled, interrupted…).
    public var status: String
    public var error: String?
    public var agentName: String?
    public var taskType: String
    public var createdAt: Date
    public var updatedAt: Date

    public static let maxTextBytes = 256 * 1024

    public init(
        id: String,
        title: String,
        prompt: String,
        output: String,
        status: String,
        error: String? = nil,
        agentName: String? = nil,
        taskType: String = "general",
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.title = title
        self.prompt = prompt
        self.output = output
        self.status = status
        self.error = error
        self.agentName = agentName
        self.taskType = taskType
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public protocol ImportedHistoryStore: Sendable {
    /// Newest first.
    func importedTasks() async throws -> [ImportedTask]
    /// Inserts the ones whose id isn't there yet; returns how many were new.
    @discardableResult func add(_ tasks: [ImportedTask]) async throws -> Int
}

public struct MinionsImportReport: Equatable, Sendable {
    public var agents = 0
    public var templates = 0
    public var schedules = 0
    public var tasks = 0
    /// What wasn't brought across, and why (names and counts only).
    public var notes: [String] = []

    public init() {}

    public var summary: String {
        "Imported \(agents) agent\(agents == 1 ? "" : "s"), \(templates) template\(templates == 1 ? "" : "s"), \(schedules) schedule\(schedules == 1 ? "" : "s") (paused) and \(tasks) finished task\(tasks == 1 ? "" : "s")."
    }
}

public enum MinionsImport {
    // MARK: Minions' shapes (only the fields used; anything else is ignored)

    struct SourceAgent: Decodable {
        var id: String
        var name: String
        var description: String?
        var instructions: String?
    }

    struct SourceGrants: Decodable {
        var readWorkspace: Bool?
        var sandboxed: Bool?
        var webAccess: Bool?
        var delegate: Bool?
        var onion: Bool?

        var capabilities: Set<Capability> {
            var out: Set<Capability> = []
            if readWorkspace == true { out.insert(.workspaceRead) }
            if sandboxed == true { out.insert(.sandbox) }
            if webAccess == true { out.formUnion([.webSearch, .webFetch]) }
            // D-056: Minions' onion grant also needed web access.
            if webAccess == true, onion == true { out.insert(.webOnion) }
            if delegate == true { out.insert(.delegation) }
            return out
        }
    }

    struct SourceTemplate: Decodable {
        var name: String
        var prompt: String
        var agentId: String?
        var type: String?
        var grants: SourceGrants

        enum CodingKeys: String, CodingKey { case name, prompt, agentId, type }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            prompt = try c.decode(String.self, forKey: .prompt)
            agentId = try c.decodeIfPresent(String.self, forKey: .agentId)
            type = try c.decodeIfPresent(String.self, forKey: .type)
            grants = try SourceGrants(from: decoder)
        }
    }

    struct SourceRepeat: Decodable {
        var kind: String
        var date: String?
        var days: [Int]?
    }

    struct SourceSchedule: Decodable {
        var name: String
        var prompt: String
        var agentId: String?
        var type: String?
        var `repeat`: SourceRepeat
        var time: String
        var grants: SourceGrants

        enum CodingKeys: String, CodingKey { case name, prompt, agentId, type, `repeat`, time }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            prompt = try c.decode(String.self, forKey: .prompt)
            agentId = try c.decodeIfPresent(String.self, forKey: .agentId)
            type = try c.decodeIfPresent(String.self, forKey: .type)
            `repeat` = try c.decode(SourceRepeat.self, forKey: .repeat)
            time = try c.decode(String.self, forKey: .time)
            grants = try SourceGrants(from: decoder)
        }
    }

    struct SourceTask: Decodable {
        var id: String
        var title: String?
        var prompt: String
        var status: String
        var agent: String?
        var output: String?
        var error: String?
        var createdAt: Int64
        var updatedAt: Int64?
        var type: String?
        var parent: String?
    }

    // MARK: Mapping

    static func taskType(_ text: String?) -> TaskType { text.flatMap(TaskType.init(rawValue:)) ?? .general }

    /// Minions' days are 0 = Monday … 6 = Sunday; Calendar's are 1 = Sunday … 7 = Saturday.
    static func calendarWeekday(_ day: Int) -> Int? {
        (0...6).contains(day) ? (day + 1) % 7 + 1 : nil
    }

    static func cadence(_ r: SourceRepeat, time: String, calendar: Calendar) -> Cadence? {
        let parts = time.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2, (0...23).contains(parts[0]), (0...59).contains(parts[1]) else { return nil }
        let (h, m) = (parts[0], parts[1])
        switch r.kind {
        case "daily": return .daily(hour: h, minute: m)
        case "weekdays": return .weekly(weekdays: [2, 3, 4, 5, 6], hour: h, minute: m)
        case "weekly":
            let days = Set((r.days ?? []).compactMap(calendarWeekday))
            return days.isEmpty ? nil : .weekly(weekdays: days, hour: h, minute: m)
        case "once":
            let ymd = (r.date ?? "").split(separator: "-").compactMap { Int($0) }
            guard ymd.count == 3,
                let at = calendar.date(
                    from: DateComponents(year: ymd[0], month: ymd[1], day: ymd[2], hour: h, minute: m)
                )
            else { return nil }
            return .once(at)
        default: return nil
        }
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        var cut = String(decoding: Data(text.utf8.prefix(limit)), as: UTF8.self)
        while cut.utf8.count > limit { cut.removeLast() }
        return cut + "\n\n[Shortened on import.]"
    }

    // MARK: Run

    public static func run(
        _ source: MinionsSource,
        into stores: EngineStores,
        now: Date = Date(),
        calendar: Calendar = .current
    ) async throws -> MinionsImportReport {
        var report = MinionsImportReport()
        let decoder = JSONDecoder()
        func decode<T: Decodable>(_ rows: [Data], _ kind: String) -> [T] {
            var out: [T] = []
            var bad = 0
            for row in rows {
                if let value = try? decoder.decode(T.self, from: row) { out.append(value) } else { bad += 1 }
            }
            if bad > 0 { report.notes.append("\(bad) \(kind) couldn't be read and were left out.") }
            return out
        }

        // Agents: by name; an existing name keeps the existing agent.
        var agentIDs: [String: UUID] = [:]  // Minions id → ours
        var agentNames: [String: String] = [:]  // Minions id → name
        let existing = try await stores.agents.agents()
        for agent in decode(source.agents, "agents") as [SourceAgent] {
            let name = String(agent.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
            agentNames[agent.id] = name
            if let found = existing.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                agentIDs[agent.id] = found.id
                continue
            }
            var instructions = (agent.instructions ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if let description = agent.description?.trimmingCharacters(in: .whitespacesAndNewlines),
                !description.isEmpty
            {
                instructions = description + (instructions.isEmpty ? "" : "\n\n" + instructions)
            }
            if instructions.isEmpty { instructions = "You are \(name)." }
            let profile = AgentProfile(
                name: name,
                instructions: clip(instructions, TaskLimits.maxInstructionsBytes - 64)
            )
            do {
                try await stores.agents.saveAgent(profile)
                agentIDs[agent.id] = profile.id
                report.agents += 1
            } catch {
                report.notes.append("The agent \(name) couldn't be saved: \(error.localizedDescription)")
            }
        }
        if report.agents > 0 {
            report.notes.append(
                "Imported agents may be given nothing yet: choose what tasks may give each one on the Agents page."
            )
        }

        // Templates and schedules both need an agent of ours.
        var templateNames = Set(try await stores.templates.templates().map { $0.name.lowercased() })
        func template(name: String, prompt: String, agentId: String?, type: String?, grants: SourceGrants)
            async throws -> TaskTemplate?
        {
            guard let agentId, let agentID = agentIDs[agentId] else {
                report.notes.append(
                    "\(name) has no agent of its own (Minions' \"any free agent\") and was left out."
                )
                return nil
            }
            let made = TaskTemplate(
                name: String(name.prefix(TaskLimits.maxNameBytes)),
                agentID: agentID,
                request: prompt,
                grants: grants.capabilities,
                taskType: taskType(type)
            )
            if let problem = made.problems.first {
                report.notes.append("\(name) was left out: \(problem)")
                return nil
            }
            try await stores.templates.save(made)
            templateNames.insert(made.name.lowercased())
            return made
        }

        for t in decode(source.templates, "templates") as [SourceTemplate] {
            guard !templateNames.contains(t.name.lowercased()) else { continue }
            if try await template(
                name: t.name,
                prompt: t.prompt,
                agentId: t.agentId,
                type: t.type,
                grants: t.grants
            )
                != nil
            {
                report.templates += 1
            }
        }

        let scheduleNames = Set(try await stores.schedules.schedules().map { $0.name.lowercased() })
        for s in decode(source.schedules, "schedules") as [SourceSchedule] {
            guard !scheduleNames.contains(s.name.lowercased()) else { continue }
            guard let cadence = cadence(s.repeat, time: s.time, calendar: calendar) else {
                report.notes.append("\(s.name): its timing couldn't be read, so it was left out.")
                continue
            }
            guard
                let made = try await template(
                    name: s.name,
                    prompt: s.prompt,
                    agentId: s.agentId,
                    type: s.type,
                    grants: s.grants
                )
            else { continue }
            _ = try await stores.schedules.save(
                Schedule(name: s.name, templateID: made.id, cadence: cadence, enabled: false),
                now: now,
                calendar: calendar
            )
            report.schedules += 1
        }

        // History: finished top-level tasks, read-only.
        var history: [ImportedTask] = []
        var unfinished = 0
        for t in decode(source.tasks, "tasks") as [SourceTask] {
            guard ["completed", "failed", "cancelled", "interrupted"].contains(t.status) else {
                unfinished += 1
                continue
            }
            let title = (t.title?.isEmpty == false ? t.title! : String(t.prompt.prefix(80)))
            history.append(
                ImportedTask(
                    id: String(t.id.prefix(128)),
                    title: String(title.prefix(200)),
                    prompt: clip(t.prompt, ImportedTask.maxTextBytes),
                    output: clip(t.output ?? "", ImportedTask.maxTextBytes),
                    status: t.status,
                    error: t.error.map { String($0.prefix(2000)) },
                    agentName: t.agent.flatMap { agentNames[$0] } ?? t.agent,
                    taskType: taskType(t.type).rawValue,
                    createdAt: Date(timeIntervalSince1970: TimeInterval(t.createdAt) / 1000),
                    updatedAt: Date(timeIntervalSince1970: TimeInterval(t.updatedAt ?? t.createdAt) / 1000)
                )
            )
        }
        if unfinished > 0 {
            report.notes.append(
                "\(unfinished) unfinished task\(unfinished == 1 ? " was" : "s were") left out (nothing is replayed)."
            )
        }
        report.tasks = try await stores.history.add(history)
        return report
    }
}
