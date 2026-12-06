import ArgumentParser
import Foundation
import MinionsCore
import MinionsEngine
import MinionsPresentation
import MinionsStore
import Synchronization

/// UI pass (5 Dec, user): fills a scratch data folder with a well-used history so every page can
/// be checked under volume — many agents and teams, tasks in every state over the last month,
/// very long names, requests, answers, tool arguments and failure reasons, unbroken strings,
/// markdown tables and code, agent messages, artifacts, templates, schedules and skills.
/// Everything goes through the stores, so the audit chain and status events are real.
/// Synthetic only: nothing is read from the user's data, and the app's own folder is refused.
struct DemoDataCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "demo-data",
        abstract:
            "Fill a scratch data folder with synthetic history for UI checks (never the app's own folder)."
    )

    @Option(help: "The scratch data folder to fill (created if needed).")
    var data: String

    @Option(help: "Tasks to create (spread over the last 30 days).")
    var tasks = 180

    @Option(help: "Seed for the pseudo-random choices, so a run can be repeated.")
    var seed: UInt64 = 7

    func run() async throws {
        let target = URL(fileURLWithPath: data, isDirectory: true).standardizedFileURL
        guard target.path != MinionsStores.defaultDirectory(environment: [:]).standardizedFileURL.path else {
            throw ValidationError("--data cannot be the app's own data folder.")
        }
        try FileManager.default.createDirectory(
            at: target,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var seeder = try DemoSeeder(folder: target, seed: seed)
        let report = try await seeder.run(taskCount: max(1, tasks))
        print(report)
    }
}

/// A clock the seeder moves, so records carry dates spread over a month.
private final class DemoClock: Sendable {
    private let value: Mutex<Date>
    init(_ start: Date) { value = Mutex(start) }
    var now: Date { value.withLock { $0 } }
    func set(_ date: Date) { value.withLock { $0 = date } }
    func advance(_ seconds: TimeInterval) { value.withLock { $0 = $0.addingTimeInterval(seconds) } }
}

/// SplitMix64: repeatable choices without Foundation's random.
private struct DemoRandom {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func int(_ range: Range<Int>) -> Int { range.lowerBound + Int(next() % UInt64(range.count)) }
    mutating func chance(_ p: Double) -> Bool { Double(next() % 10_000) / 10_000 < p }
    mutating func pick<T>(_ items: [T]) -> T { items[int(0..<items.count)] }
}

private struct DemoSeeder {
    let clock: DemoClock
    let tasks: GRDBTaskStore
    let ledger: TaskLedger
    let messages: GRDBMessageStore
    let artifacts: FileArtifactStore
    let templates: GRDBTemplateStore
    let schedules: GRDBScheduleStore
    let skills: GRDBSkillStore
    var random: DemoRandom
    var sentMessages = 0

    init(folder: URL, seed: UInt64) throws {
        let start = Date().addingTimeInterval(-30 * 86_400)
        let clock = DemoClock(start)
        let now: @Sendable () -> Date = { clock.now }
        let database = try MinionsDatabase(url: folder.appendingPathComponent(MinionsStores.databaseName))
        self.clock = clock
        tasks = GRDBTaskStore(database: database, now: now)
        ledger = TaskLedger(database: database, outbox: GRDBStatusOutbox(database: database), now: now)
        messages = GRDBMessageStore(database: database, now: now)
        artifacts = try FileArtifactStore(
            database: database,
            root: folder.appendingPathComponent(MinionsStores.artifactsFolderName, isDirectory: true),
            now: now
        )
        templates = GRDBTemplateStore(database: database)
        schedules = GRDBScheduleStore(database: database)
        skills = GRDBSkillStore(database: database)
        random = DemoRandom(state: seed)
    }

    mutating func run(taskCount: Int) async throws -> String {
        let agents = try await seedAgents()
        var created: [TaskRecord] = []
        let span: TimeInterval = 30 * 86_400 - 3_600
        for index in 0..<taskCount {
            // Oldest first, ending about an hour ago; the last few stay live (running/waiting/queued).
            clock.set(Date().addingTimeInterval(-span + span * Double(index) / Double(taskCount)))
            let live = index >= taskCount - 6
            created.append(try await seedTask(index: index, agents: agents, earlier: created, live: live))
        }
        let messageCount = sentMessages
        let (templateCount, scheduleCount) = try await seedTemplatesAndSchedules(agents: agents)
        let skillCount = try await seedSkills()
        return """
            demo data: \(agents.count) agents in \(Set(agents.compactMap { $0.team }).count) teams, \
            \(created.count) tasks, \(messageCount) agent messages, \(templateCount) templates, \
            \(scheduleCount) schedules, \(skillCount) skills
            """
    }

    // MARK: Agents

    mutating func seedAgents() async throws -> [AgentProfile] {
        let teams: [(String?, [String])] = [
            ("Platform Engineering", ["Orchestrator", "Coder", "Tester", "Reviewer", "Release Manager"]),
            (
                "Novel Writing",
                ["Author", "Story Researcher", "Line Editor", "Continuity Checker", "Blurb Writer"]
            ),
            // The longest a team name may be (60 characters).
            (
                "Penetration Testing and Red Team Operations (Authorised Only",
                ["Recon Lead", "Web App Tester", "Report Writer", "Scope Guardian"]
            ),
            ("Incident Response", ["Triage Analyst", "Timeline Builder", "Comms Drafter"]),
            (
                "Data & Analytics",
                ["SQL Analyst", "Dashboard Designer", "Statistician", "Data Quality Auditor"]
            ),
            ("Harness Improvement", ["Improver", "Coach", "Verifier", "Critic"]),
            ("Customer Support — EMEA / APAC rota", ["Tier 1 Responder", "Escalation Writer"]),
            ("Docs", ["Docs Writer", "API Reference Builder", "Screenshot Taker"]),
            (
                nil,
                [
                    "Senior Distributed Systems Reliability Engineer and On-Call Escalation Coordinator",
                    "Ünïcödé Tëst — 日本語のエージェント 🚀",
                    "x",
                    "Scratch",
                    "AgentWithAVeryLongNameThatHasNoSpacesAtAllSoItCannotWrapAnywhereNaturally",
                ]
            ),
        ]
        let models: [String?] = [
            nil, nil, "Ornith-1.5-9B-MLX-q8", "Qwen3.5-4B-thinking-mlx-8bit",
            "Unhinged-Qwen3.8-27B-MLX-MXFP8",
            "Unhinged-Qwen3.8-Flash-Next-120B-Q4_K_M-GGUF", "LM Studio",
        ]
        let grantSets: [Set<Capability>] = [
            [], [.workspaceRead], [.workspaceRead, .sandbox], [.webSearch, .webFetch],
            [.messaging, .delegation], Set(Capability.allCases),
        ]
        var result: [AgentProfile] = []
        for (team, names) in teams {
            for name in names {
                let long = random.chance(0.25)
                let agent = AgentProfile(
                    name: name,
                    instructions: long
                        ? DemoText.longInstructions(for: name)
                        : "You are \(name). Be concise and cite sources.",
                    allowedCapabilities: random.pick(grantSets),
                    model: random.pick(models),
                    team: team,
                    contextLimit: random.chance(0.3) ? random.pick([8_192, 32_768, 65_536, 262_144]) : nil
                )
                try await tasks.saveAgent(agent)
                result.append(agent)
            }
        }
        return result
    }

    // MARK: Tasks

    mutating func seedTask(index: Int, agents: [AgentProfile], earlier: [TaskRecord], live: Bool) async throws
        -> TaskRecord
    {
        let agent = random.pick(agents)
        let projects: [String?] = [
            nil, nil, "Website relaunch", "Q4 security review", "Book 2: The Harbour",
            "Customer churn analysis, Northern Europe (FY26 board pack!)", "Infra",
        ]
        let parent: TaskRecord? = (!earlier.isEmpty && random.chance(0.12)) ? random.pick(earlier) : nil
        let request = DemoText.request(&random, index: index)
        let new = NewTask(
            agentID: agent.id,
            request: request,
            grants: agent.allowedCapabilities,
            parentID: parent?.id,
            taskType: random.pick(TaskType.allCases),
            project: parent == nil ? random.pick(projects) : nil
        )
        var task = try await ledger.create(
            new,
            by: parent == nil ? .user : .agent(id: agent.id, name: agent.name)
        )
        _ = try await tasks.appendMessage(
            taskID: task.id,
            role: .user,
            content: request,
            toolCallID: nil,
            toolCalls: [],
            images: []
        )

        if live {
            switch index % 3 {
            case 0: return task  // stays queued
            case 1:
                clock.advance(4)
                task = try await move(task, to: .running)
                try await toolExchange(task, count: 2)
                return task
            default:
                clock.advance(4)
                task = try await move(task, to: .running)
                try await toolExchange(task, count: 1)
                let question = DemoText.question(&random)
                _ = try await tasks.appendStep(
                    taskID: task.id,
                    NewTaskStep(kind: .question, content: question)
                )
                return try await ledger.move(
                    taskID: task.id,
                    to: .waiting,
                    reason: .user,
                    failureReason: nil,
                    finalAnswer: nil,
                    by: .agent(id: agent.id, name: agent.name)
                )
            }
        }

        clock.advance(Double(random.int(2..<20)))
        task = try await move(task, to: .running)
        let calls = random.int(0..<7)
        try await toolExchange(task, count: calls)
        clock.advance(Double(random.int(5..<900)))
        _ = try await tasks.recordUsage(
            taskID: task.id,
            delta: TaskUsage(
                steps: calls + 1,
                toolCalls: calls,
                tokens: random.int(300..<120_000),
                wallClockSeconds: Double(random.int(2..<1_800))
            )
        )

        let roll = random.int(0..<100)
        if roll < 70 {
            let answer = DemoText.answer(&random)
            _ = try await tasks.appendMessage(
                taskID: task.id,
                role: .assistant,
                content: answer,
                toolCallID: nil,
                toolCalls: [],
                images: []
            )
            var attachment: [UUID] = []
            if random.chance(0.2) {
                attachment = [
                    try await artifacts.put(
                        Data(DemoText.artifact(&random).utf8),
                        draft: ArtifactDraft(
                            name: random.pick([
                                "report.md", "summary.txt", "findings-2026-12-01-final-FINAL-v3-reviewed.md",
                                "chapter-07.md", "results.csv", "notes",
                            ]),
                            mediaType: "text/plain",
                            taskID: task.id,
                            agentID: agent.id
                        )
                    ).id
                ]
            }
            // A message can only come from a running task.
            if random.chance(0.4) {
                var recipient = random.pick(agents)
                if recipient.id == agent.id { recipient = agents[(index + 1) % agents.count] }
                if recipient.id != agent.id {
                    _ = try await messages.send(
                        NewAgentMessage(
                            senderAgentID: agent.id,
                            senderTaskID: task.id,
                            recipientAgentID: recipient.id,
                            text: DemoText.message(&random),
                            artifactIDs: attachment
                        )
                    )
                    sentMessages += 1
                }
            }
            return try await ledger.move(
                taskID: task.id,
                to: .completed,
                reason: nil,
                failureReason: nil,
                finalAnswer: answer,
                by: .system
            )
        } else if roll < 88 {
            return try await ledger.move(
                taskID: task.id,
                to: .failed,
                reason: nil,
                failureReason: DemoText.failure(&random),
                finalAnswer: nil,
                by: .system
            )
        } else {
            return try await ledger.move(
                taskID: task.id,
                to: .cancelled,
                reason: nil,
                failureReason: nil,
                finalAnswer: nil,
                by: .user
            )
        }
    }

    func move(_ task: TaskRecord, to state: TaskState) async throws -> TaskRecord {
        try await ledger.move(
            taskID: task.id,
            to: state,
            reason: nil,
            failureReason: nil,
            finalAnswer: nil,
            by: .system
        )
    }

    mutating func toolExchange(_ task: TaskRecord, count: Int) async throws {
        for call in 0..<count {
            let (name, arguments, result) = DemoText.tool(&random)
            let id = "call_\(task.id.uuidString.prefix(8))_\(call)"
            _ = try await tasks.appendMessage(
                taskID: task.id,
                role: .assistant,
                content: random.chance(0.4) ? "Let me check that." : "",
                toolCallID: nil,
                toolCalls: [ToolCall(id: id, name: name, argumentsJSON: arguments)],
                images: []
            )
            _ = try await tasks.appendStep(
                taskID: task.id,
                NewTaskStep(kind: .toolCall, content: arguments, toolName: name, toolCallID: id)
            )
            clock.advance(Double(random.int(1..<40)))
            _ = try await tasks.appendMessage(
                taskID: task.id,
                role: .tool,
                content: result,
                toolCallID: id,
                toolCalls: [],
                images: []
            )
            _ = try await tasks.appendStep(
                taskID: task.id,
                NewTaskStep(kind: .toolResult, content: result, toolName: name, toolCallID: id)
            )
        }
    }

    // MARK: Templates, schedules, skills

    mutating func seedTemplatesAndSchedules(agents: [AgentProfile]) async throws -> (Int, Int) {
        var saved: [TaskTemplate] = []
        for (index, name) in DemoText.templateNames.enumerated() {
            let template = TaskTemplate(
                name: name,
                agentID: random.pick(agents).id,
                request: index % 4 == 0 ? DemoText.longRequest : DemoText.request(&random, index: index),
                grants: random.chance(0.5) ? [.workspaceRead] : [.webSearch, .webFetch],
                taskType: random.pick(TaskType.allCases),
                workspacePath: index % 3 == 0
                    ? "/Users/someone/Documents/Projects/a-very-long-folder-name/with/many/levels/src" : nil
            )
            try await templates.save(template)
            saved.append(template)
        }
        let cadences: [Cadence] = [
            .daily(hour: 9, minute: 0), .weekly(weekdays: [2, 4, 6], hour: 17, minute: 30), .everyHours(6),
            .once(Date().addingTimeInterval(86_400 * 3)),
            .weekly(weekdays: [1, 2, 3, 4, 5, 6, 7], hour: 6, minute: 5),
        ]
        var count = 0
        for (index, template) in saved.prefix(14).enumerated() {
            let schedule = Schedule(
                name: index == 3
                    ? "Nightly dependency audit across every repository in the monorepo, with a summary to the team"
                    : template.name,
                templateID: template.id,
                cadence: cadences[index % cadences.count],
                enabled: index % 4 != 1
            )
            _ = try await schedules.save(schedule, now: Date(), calendar: .current)
            count += 1
        }
        return (saved.count, count)
    }

    func seedSkills() async throws -> Int {
        for (name, description) in DemoText.skills {
            _ = try await skills.save(
                SkillDraft(
                    name: name,
                    description: description,
                    instructions:
                        "## When to use\n\n\(description)\n\n## Steps\n\n1. Read the brief.\n2. Do the work.\n3. Check it against the checklist.\n",
                    resources: name.hasPrefix("house")
                        ? ["checklist.md": "- [ ] Spelling\n- [ ] Links\n"] : [:]
                )
            )
        }
        return DemoText.skills.count
    }
}

/// The synthetic text: ordinary lengths mostly, with the long and awkward cases the UI must survive.
private enum DemoText {
    static let shortRequests = [
        "Summarise the release notes.", "Fix the failing test in Parser.swift.", "What changed since Monday?",
        "Draft chapter 7.", "Find three sources on harbour dredging costs.", "Yes please.", "ok",
        "Review PR 412 for security issues.", "Write unit tests for the date formatter.",
        "Rename the `TaskQueue` actor to `Scheduler` everywhere and update the docs.",
    ]

    static let longRequest = """
        Please go through the whole of the onboarding documentation in the workspace (every Markdown file \
        under docs/, including the archived ones) and produce a single, consistent guide. Keep the original \
        headings where they still make sense, merge duplicated sections, flag anything that contradicts the \
        current behaviour of the app, and list every screenshot that is out of date. When you are not sure \
        whether something is still true, ask me rather than guessing.

        Constraints:
        - British spelling throughout.
        - No section longer than about 400 words.
        - Keep code samples runnable; if one no longer compiles, mark it with a TODO instead of fixing it silently.
        - Put a table of the changes you made at the end, with the file, the section and the reason.

        Background: the docs were written by four different people over two years and the tone varies a lot. \
        The audience is a new team member on their first day, who knows Swift but not this codebase.
        """

    static let unbroken =
        "https://example.com/a/really/long/path/that/goes/on/and/on/without/any/spaces/at/all?query=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa&token=0123456789abcdef0123456789abcdef0123456789abcdef"

    static func request(_ random: inout DemoRandom, index: Int) -> String {
        switch index % 11 {
        case 0: longRequest
        case 5: "Fetch this and tell me what it says: " + unbroken
        case 8: String(repeating: "Very long single-line request without a break ", count: 12)
        default: random.pick(shortRequests)
        }
    }

    static func question(_ random: inout DemoRandom) -> String {
        random.pick([
            "Which branch should I compare against: main or release/0.1?",
            "The workspace has two README files (README.md and docs/README.md) that disagree about the install steps. Which one is right, and should I delete the other or keep both and add a note pointing from one to the other?",
        ])
    }

    static func answer(_ random: inout DemoRandom) -> String {
        random.pick([
            "Done. The test passes now.",
            """
            ## Summary

            I compared the three sources and the figures mostly agree.

            | Source | Year | Cost per m³ | Notes |
            |---|---|---|---|
            | Port authority report | 2024 | NZ$ 18.40 | Includes disposal at sea |
            | Contractor tender (redacted) | 2025 | NZ$ 22.10 | Excludes mobilisation, which was quoted separately at a fixed fee |
            | Council minutes | 2023 | NZ$ 16.90 | Maintenance dredging only |

            ```swift
            let total = volumes.reduce(0) { $0 + $1.cubicMetres * rate(for: $1.kind, year: $1.year, includeDisposal: true) }
            ```

            1. The 2025 tender is the outlier.
            2. Disposal accounts for most of the difference.
            """,
            String(
                repeating: "This answer is deliberately long so the thread has to scroll and wrap properly. ",
                count: 40
            ),
            "Result: " + unbroken,
        ])
    }

    static func failure(_ random: inout DemoRandom) -> String {
        random.pick([
            "budget: step limit reached (12 turns)",
            "The model stopped answering: the context window (32,768 tokens) was full after compaction, and the last tool result alone was 41,200 tokens. Try a smaller read_file range or a model with a larger window.",
            "interrupted: the app quit while the task was running",
            "sandbox: the container service isn't running (start it with `container system start`)",
            "web: refused https://tracker.example.net/pixel.gif (not on the task's address list)",
        ])
    }

    static func tool(_ random: inout DemoRandom) -> (String, String, String) {
        random.pick([
            (
                "read_file", #"{"path":"Sources/App/Parser.swift"}"#,
                "import Foundation\n\nstruct Parser {\n    func parse(_ s: String) -> [Token] { [] }\n}\n"
            ),
            (
                "search_files", #"{"query":"TaskQueue","glob":"**/*.swift"}"#,
                (1...30).map { "Sources/Engine/File\($0).swift:\($0 * 7): let queue = TaskQueue()" }.joined(
                    separator: "\n"
                )
            ),
            ("web_fetch", #"{"url":"\#(unbroken)"}"#, "403 Forbidden"),
            (
                "run_command",
                #"{"command":"swift test --filter ParserTests 2>&1 | tail -50","timeout_seconds":600,"working_directory":"/workspace/very/deep/folder/structure/that/keeps/going"}"#,
                "Test Suite 'ParserTests' passed.\n\t Executed 42 tests, with 0 failures (0 unexpected) in 1.204 seconds"
            ),
            ("ask_user", #"{"question":"Which branch?"}"#, "main"),
            ("message_teammate", #"{"to":"Reviewer","text":"Ready for review."}"#, "sent"),
        ])
    }

    static func message(_ random: inout DemoRandom) -> String {
        random.pick([
            "Ready for review.",
            "I've attached the draft. The second half still needs a pass for tone; I flagged three paragraphs with TODO.",
            String(
                repeating: "Here is a long hand-over note with every detail of what I tried and why. ",
                count: 15
            ),
            unbroken,
        ])
    }

    static func artifact(_ random: inout DemoRandom) -> String {
        random.pick([
            "# Report\n\nAll good.\n", "a,b,c\n1,2,3\n", String(repeating: "line of text\n", count: 400),
        ])
    }

    static func longInstructions(for name: String) -> String {
        "You are \(name).\n\n"
            + (1...25).map {
                "\($0). Follow the house rules for this kind of work, check your sources, and say plainly what you could not verify."
            }.joined(separator: "\n")
    }

    static let templateNames = [
        "Weekly status report", "Triage new issues", "Draft release notes",
        "Summarise the week's incidents for the leadership team, with timelines, owners and follow-ups",
        "Dependency audit", "Chapter outline", "Check broken links", "Translate the changelog into German",
        "Daily standup notes", "Security headers check", "A", "Backlog grooming",
        "Monthly cost report from the cloud billing export (CSV in the workspace)", "Proofread",
        "Regenerate API reference", "Competitor watch", "Benchmark the 4B", "Rotate test fixtures",
    ]

    static let skills: [(String, String)] = [
        ("house-style", "British spelling, short sentences, no jargon."),
        ("swift-testing", "Write tests with Swift Testing (#expect, @Test), one behaviour per test."),
        (
            "incident-timeline",
            "Builds a minute-by-minute incident timeline from logs, chat exports and the audit trail, marking every gap, every assumption and every time zone conversion explicitly so a reviewer can check it."
        ),
        ("sql-review", "Reviews SQL for injection, missing indexes and N+1 queries."),
        ("blurb", "Back-cover copy under 150 words."),
        ("pdf-reading", "Read PDFs page by page with view_image."),
        ("changelog", "Keep a Changelog format."),
        ("threat-model", "STRIDE per component, with mitigations."),
        ("csv-cleaning", "Normalise dates, trim cells, report dropped rows."),
        ("a", "x"),
    ]
}
