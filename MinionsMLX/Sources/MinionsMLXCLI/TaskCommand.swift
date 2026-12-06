import ArgumentParser
import Foundation
import MinionsCore
import MinionsEngine
import MinionsMLX
import MinionsPresentation
import MinionsStore
import MinionsWeb
import Synchronization

struct TaskCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "task",
        abstract: "Run agent tasks through the queue and the agent loop.",
        subcommands: [TaskRun.self, TaskContinue.self, TaskChanges.self, TaskApply.self]
    )
}

/// The model and sampling options `task run` and `task continue` share.
struct GenerationOptions: ParsableArguments {
    @Option(help: "Model folder (default: the first model under $MINIONS_MODELS or ./models).")
    var model: String?

    @Flag(help: "Use the stub backend: no weights, a canned answer.")
    var stub = false

    @Option(
        help:
            "Tokens per model turn, reasoning included (default: automatic, 8192 or a quarter of the context window; D-096)."
    )
    var turnTokens: Int?

    @Flag(help: "Print each model turn's output tokens and a summary at the end (D-096).")
    var turnLengths = false

    @Option(help: "Sampling temperature.")
    var temperature = 0.6

    @Option(help: "Sampling top-p (default: the backend's).")
    var topP: Double?

    @Option(help: "Sampling top-k (default: the backend's).")
    var topK: Int?

    @Option(help: "Sampling min-p (default: the backend's).")
    var minP: Double?

    @Flag(help: "Ask the chat template to skip reasoning (enable_thinking off).")
    var noThinking = false

    @Option(help: "Override the model's and agent's context limit for this run (0: never compact).")
    var contextCap: Int?

    @Option(help: "RT-008: tokens of headroom left when compacting (at most a quarter of the window).")
    var compactReserve = ContextBudget.defaultReserve

    @Flag(help: "Also print the model's reasoning.")
    var verbose = false

    @Option(
        help:
            "SearXNG answers web_search instead of DuckDuckGo: `managed` runs the app's own (a container on 127.0.0.1, started on the first search, stopped at the end), or give your own instance's address (e.g. http://127.0.0.1:8888; its JSON format must be enabled). Only that address is called, directly."
    )
    var searxng: String?

    @Option(
        help:
            "Send all web traffic (lookups too) through this VPN client's SOCKS5 server, e.g. 127.0.0.1:1080; nothing goes direct, and search uses DuckDuckGo (ST-005)."
    )
    var exitSocks: String?

    func validate() throws {
        if let exitSocks, SocksEndpoint(exitSocks) == nil {
            throw ValidationError("--exit-socks takes an IP address and port, e.g. 127.0.0.1:1080.")
        }
        do { _ = try SearchChoice.parse(searxng: searxng) } catch {
            throw ValidationError("--searxng: `managed`, or " + SearXNG.usage + ".")
        }
    }

    var search: SearchChoice {
        get throws { try SearchChoice.parse(searxng: searxng) }
    }

    var loopOptions: AgentLoopOptions {
        var options = AgentLoopOptions(
            maxTokens: turnTokens,
            temperature: temperature,
            sampling: Sampling(topP: topP, topK: topK, minP: minP),
            enableThinking: noThinking ? false : nil,
            compaction: contextCap == 0
                ? nil : CompactionSettings(cap: contextCap, reserve: max(0, compactReserve))
        )
        if turnLengths {
            options.onTurn = { report in
                let n = TurnLog.shared.add(report)
                TaskConsole.note(
                    "turn \(n): \(report.completionTokens) output tokens (limit \(report.limit))"
                        + (report.ranOutThinking ? ", ran out while thinking" : "")
                )
            }
        }
        return options
    }

    func backend() async throws -> any EngineBackend {
        if stub { return StubBackend() }
        let exit = exitSocks.flatMap(SocksEndpoint.init).map(EgressExit.vpn) ?? .direct
        // SearXNG would make its own requests around the exit.
        let mlx = MLXBackend(
            modelDirectory: try resolveModel(model),
            search: exit == .direct ? try search : .duckDuckGo
        )
        mlx.webFetcher.setExit(exit)
        // D-101: external engines' API keys from the Keychain, by folder name.
        mlx.library.engineKeys = { name in
            guard let key = try? ExternalEngineSpec.credentialKey(folder: name),
                let secret = try? await KeychainCredentialStore().secret(for: key)
            else { return nil }
            return String(decoding: secret.bytes, as: UTF8.self)
        }
        if let socks = exit.socks { TaskConsole.note("web exit: VPN via \(socks)") }
        switch mlx.webFetcher.search {
        case .searxng(let origin): TaskConsole.note("web_search: SearXNG at \(origin.absoluteString)")
        case .managedSearXNG:
            TaskConsole.note("web_search: the app's own SearXNG (started on the first search)")
        case .duckDuckGo: break
        }
        TaskConsole.note("loading \(mlx.library.modelName)…")
        let started = Date()
        try await mlx.library.load()
        TaskConsole.note("loaded in \(Ask.seconds(since: started))")
        return mlx
    }
}

/// The budget options `task run` and `task continue` share.
struct BudgetOptions: ParsableArguments {
    @Option(help: "Budget: model turns.")
    var maxSteps = 12

    @Option(help: "Budget: tokens.")
    var maxTokens = 60_000

    @Option(help: "Budget: seconds.")
    var maxSeconds = 600

    var budget: TaskBudget {
        TaskBudget(maxSteps: maxSteps, maxTokens: maxTokens, maxWallClockSeconds: maxSeconds)
    }
}

/// One task, end to end: an agent, a queued task, the queue and the loop on the real model, with
/// each step printed as it is stored. The live acceptance for the agent loop (RT-011, RT-013).
struct TaskRun: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Create an agent and a task, run it, and print its steps.",
        discussion: """
            Nothing is saved unless --data names a folder; with one, the task can be continued later \
            with `task continue --data <folder> <task-id> "<follow-up>"`, and the files a sandbox task \
            changed can be reviewed with `task changes` and applied to the workspace folder, file by \
            file, with `task apply`. A question from the agent (ask_user) is asked on the terminal; an \
            empty line or end of input cancels the task.
            """
    )

    @OptionGroup var generation: GenerationOptions

    @Option(help: "Keep the task in this data folder (default: in memory, nothing saved).")
    var data: String?

    @Option(help: "An image to attach to the request (repeatable; rt-006). The model must see images.")
    var image: [String] = []

    @Option(
        help:
            "The task's workspace folder. With --grant workspaceRead the agent reads it in place; with --grant sandbox its text files are copied into the task's offline sandbox, where the agent can run commands and write files (the folder itself is never changed)."
    )
    var workspace: String?

    @Option(
        help:
            "A capability for the task (repeatable): \(Capability.allCases.map(\.rawValue).joined(separator: ", ")), or web (webSearch and webFetch; needs --allow-web)."
    )
    var grant: [String] = []

    @Option(help: "Agent name.")
    var agent = "Scout"

    @Option(help: "Another agent the task's agent can message or delegate to (repeatable).")
    var teammate: [String] = []

    @Option(help: "Agent instructions.")
    var instructions = "You are a careful assistant. Be brief."

    @Option(
        help:
            "The agent's own model: a folder name beside --model (default: the agent keeps the default model)."
    )
    var agentModel: String?

    @Option(help: "The kind of work: general, code, research or writing (picks the model profile).")
    var taskType: String = "general"

    @Option(
        help:
            "A skill folder (with a SKILL.md) to import and give the agent (repeatable). Its text is read; nothing in it is run (RT-018)."
    )
    var skill: [String] = []

    @Flag(
        help:
            "Switch web access on for this run (off by default). A web grant needs it; web traffic leaves only through the app's filtering egress proxy."
    )
    var allowWeb = false

    @OptionGroup var limits: BudgetOptions

    @Option(help: "Run this many copies of the task at once (they share the one model).")
    var copies = 1

    @Argument(help: "What the agent should do.")
    var request: String

    func run() async throws {
        let grants = try TaskConsole.capabilities(grant)
        guard let type = TaskType(rawValue: taskType) else {
            throw ValidationError(
                "--task-type is one of: \(TaskType.allCases.map(\.rawValue).joined(separator: ", "))."
            )
        }
        var folder: URL?
        if let workspace {
            let url = URL(fileURLWithPath: workspace, isDirectory: true).standardizedFileURL
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                isDirectory.boolValue
            else { throw ValidationError("\(workspace) is not a folder.") }
            folder = url
        }

        // Stores first: a bad --data should fail before the model loads.
        let stores = try data.map(TaskConsole.stores(in:)) ?? MinionsStores.inMemory()
        let backend = try await generation.backend()
        let engine = MinionsEngine(
            backend: backend,
            stores: stores,
            help: HelpRetriever(chunks: HelpCorpus.chunks)
        )
        if data != nil { try await TaskConsole.recover(engine) }

        var profile =
            try await stores.agents.agents().first { $0.name == agent }
            ?? AgentProfile(name: agent, instructions: instructions)
        profile.instructions = instructions
        profile.allowedCapabilities.formUnion(grants)
        if let agentModel { profile.model = agentModel }
        for folder in skill {
            let saved = try await stores.skills.save(
                SkillFolder.read(URL(fileURLWithPath: folder, isDirectory: true))
            )
            print("skill: \(saved.name) v\(saved.version)")
            if !profile.skills.contains(saved.name) { profile.skills.append(saved.name) }
        }
        try await stores.agents.saveAgent(profile)
        let known = try await stores.agents.agents()
        for name in teammate where !known.contains(where: { $0.name == name }) {
            // A teammate may receive messages; a subtask for it gets only what is passed on.
            try await stores.agents.saveAgent(
                AgentProfile(
                    name: name,
                    instructions: "You are \(name), a helpful teammate. Be brief.",
                    allowedCapabilities: [.messaging, .workspaceRead]
                )
            )
        }

        let queue = engine.makeTaskQueue(options: generation.loopOptions)
        await queue.setWebAccess(allowWeb)
        try await TaskConsole.refuseWhilePaused(queue)
        await queue.start()
        // rt-006: attached images pass ImageIntake into the data folder (or a temp folder).
        let imageFolder =
            data.map { URL(fileURLWithPath: $0).appendingPathComponent("images") }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("minions-images")
        let attached = try image.map { path in
            try ImageIntake.intake(
                Data(contentsOf: URL(fileURLWithPath: path)),
                source: "attached: \(URL(fileURLWithPath: path).lastPathComponent)",
                into: imageFolder
            )
        }
        let new = NewTask(
            agentID: profile.id,
            request: request,
            grants: grants,
            budget: limits.budget,
            workspace: folder,
            taskType: type,
            images: attached
        )
        let task = try await queue.submit(new)
        var others: [UUID] = []
        for _ in 1..<max(1, copies) {
            var copy = new
            copy.id = UUID()
            others.append(try await queue.submit(copy).id)
        }
        TaskConsole.note(
            "task \(task.id.uuidString.lowercased()) queued for \(profile.name) (\(type.rawValue)), model: \(profile.model ?? "default (\(backend.model.modelName))")"
        )

        let final = try await TaskConsole.follow(
            task.id,
            queue: queue,
            stores: stores,
            verbose: generation.verbose
        )
        for id in others {
            while try await stores.tasks.task(id: id)?.state.isTerminal == false {
                try await Task.sleep(for: .milliseconds(200))
            }
            let other = try await stores.tasks.task(id: id)
            TaskConsole.note(
                "copy \(id.uuidString.lowercased().prefix(8)) \(other?.state.rawValue ?? "gone")"
            )
        }
        if copies > 1 {
            // Queued behind the single model slot: status events on running tasks (OB-001).
            let events = try await stores.status.events(after: 0, limit: 1000)
            let waits = events.filter { $0.event == .waiting && $0.reason == .modelSlot }
            let resumed = events.filter { $0.event == .resumed }.count
            TaskConsole.note(
                "model-slot waits: \(waits.count) across \(Set(waits.map(\.taskID)).count) task(s), "
                    + "\(resumed) resumed, all while running: \(waits.allSatisfy { $0.state == .running })"
            )
        }
        TaskConsole.note("ran on \(final.modelID ?? "no model")")
        if generation.turnLengths { TaskConsole.note("turn lengths: \(TurnLog.shared.summary)") }
        TaskConsole.note(String(format: "resident memory: %.2f GB", TaskConsole.residentGigabytes()))
        await queue.stop()
        await queue.setWebAccess(false)  // stops the proxy and a managed SearXNG
        await TaskConsole.noteChanges(of: final, engine: engine, data: data)
        try await TaskConsole.report(final, stores: stores)
    }
}

/// RT-013: continues a finished task kept in a --data folder with a follow-up, as a new task that
/// carries the earlier conversation. Only a user runs this: nothing continues by itself (ST-009).
struct TaskContinue: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "continue",
        abstract: "Continue a finished, failed, cancelled or interrupted task with a follow-up.",
        discussion: """
            The follow-up runs as a new task on the same agent copy and workspace folder, starting \
            from the earlier conversation; the earlier task is not changed. Only tasks kept with \
            `task run --data <folder>` can be continued. The earlier task's grants are kept unless \
            --grant or --no-grants is given; either way they are checked again.
            """
    )

    @OptionGroup var generation: GenerationOptions

    @Option(help: "The data folder the earlier task was kept in (as given to `task run --data`).")
    var data: String

    @Option(
        help:
            "Replace the earlier task's grants (repeatable): \(Capability.allCases.map(\.rawValue).joined(separator: ", ")), or web (webSearch and webFetch; needs --allow-web)."
    )
    var grant: [String] = []

    @Flag(help: "Continue with no grants at all.")
    var noGrants = false

    @Flag(
        help:
            "Switch web access on for this run (off by default). A web grant needs it; web traffic leaves only through the app's filtering egress proxy."
    )
    var allowWeb = false

    @OptionGroup var limits: BudgetOptions

    @Argument(help: "The id of the task to continue (printed by `task run`).")
    var taskID: String

    @Argument(help: "The follow-up message.")
    var followUp: String

    func validate() throws {
        guard UUID(uuidString: taskID) != nil else { throw ValidationError("\(taskID) is not a task id.") }
        if noGrants && !grant.isEmpty { throw ValidationError("Pass --grant or --no-grants, not both.") }
        let trimmed = followUp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ValidationError("The follow-up is empty.") }
        guard trimmed.utf8.count <= TaskLimits.maxFollowUpBytes else {
            throw ValidationError("The follow-up is longer than \(TaskLimits.maxFollowUpBytes) bytes.")
        }
    }

    func run() async throws {
        guard let earlierID = UUID(uuidString: taskID) else {
            throw ValidationError("\(taskID) is not a task id.")
        }
        let grants: Set<Capability>? =
            noGrants ? [] : (grant.isEmpty ? nil : try TaskConsole.capabilities(grant))
        // Stores and the earlier task first: a bad id should fail before the model loads.
        let stores = try TaskConsole.stores(in: data)
        guard let earlier = try await stores.tasks.task(id: earlierID) else {
            TaskConsole.note("error: no task \(taskID.lowercased()) in \(data)")
            throw ExitCode.failure
        }
        let backend = try await generation.backend()
        let engine = MinionsEngine(
            backend: backend,
            stores: stores,
            help: HelpRetriever(chunks: HelpCorpus.chunks)
        )
        try await TaskConsole.recover(engine)

        let queue = engine.makeTaskQueue(options: generation.loopOptions)
        await queue.setWebAccess(allowWeb)
        let task: TaskRecord
        do {
            task = try await queue.continueTask(
                ContinueTask(taskID: earlierID, followUp: followUp, grants: grants, budget: limits.budget)
            )
        } catch let error as ContinuationError {
            TaskConsole.note("error: " + (error.errorDescription ?? "the task cannot be continued"))
            throw ExitCode.failure
        } catch let error as TaskStoreError {
            TaskConsole.note("error: " + (error.errorDescription ?? "the task cannot be continued"))
            throw ExitCode.failure
        }
        let name = task.agentSnapshot?.name ?? "the agent"
        // Read again: launch recovery may have just marked it interrupted.
        let state = try await stores.tasks.task(id: earlier.id)?.state ?? earlier.state
        TaskConsole.note(
            "task \(task.id.uuidString.lowercased()) continues \(earlier.id.uuidString.lowercased()) "
                + "(\(state.rawValue)) for \(name) on \(backend.model.modelName)"
        )
        try await TaskConsole.refuseWhilePaused(queue)
        await queue.start()
        let final = try await TaskConsole.follow(
            task.id,
            queue: queue,
            stores: stores,
            verbose: generation.verbose
        )
        await queue.stop()
        await queue.setWebAccess(false)  // stops the proxy and a managed SearXNG
        await TaskConsole.noteChanges(of: final, engine: engine, data: data)
        try await TaskConsole.report(final, stores: stores)
    }
}

/// ST-002: shows what a sandbox task changed in its copy of the workspace. Reads only.
struct TaskChanges: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "changes",
        abstract: "Show the files a sandbox task changed, for review before `task apply`.",
        discussion: """
            The task worked on a private copy of its workspace folder; nothing in the folder has \
            changed. Each line is a file the task added, modified or deleted. Apply the ones you \
            want with `task apply --data <folder> <task-id> --revision <revision> <path>...`.
            """
    )

    @Option(help: "The data folder the task was kept in (as given to `task run --data`).")
    var data: String

    @Flag(help: "Also print what changed in each file.")
    var diff = false

    @Argument(help: "The task's id (printed by `task run`).")
    var taskID: String

    func validate() throws {
        guard UUID(uuidString: taskID) != nil else { throw ValidationError("\(taskID) is not a task id.") }
    }

    func run() async throws {
        let engine = try TaskConsole.reviewEngine(in: data)
        let review: ChangeReview
        do {
            review = try await engine.changes(taskID: UUID(uuidString: taskID) ?? UUID())
        } catch {
            TaskConsole.note("error: " + ConsoleError.text(error))
            throw ExitCode.failure
        }
        print("revision \(review.revision.uuidString.lowercased())")
        if review.files.isEmpty { print("no changed files") }
        for file in review.files {
            print(TaskConsole.line(for: file))
            if diff {
                for line in ChangeDiff.lines(before: file.before, after: file.after) { print("    " + line) }
            }
        }
        for warning in review.warnings { TaskConsole.note("warning: " + warning) }
        let waiting = review.files.filter { !$0.applied }
        if !waiting.isEmpty {
            TaskConsole.note(
                "\(waiting.count) file(s) not applied. To apply some: task apply --data \(data) "
                    + "\(taskID.lowercased()) --revision \(review.revision.uuidString.lowercased()) <path>..."
            )
        }
    }
}

/// ST-002: applies the files the user names to the task's workspace folder. There is no "all":
/// reviewing each file is the point. A file changed in the folder since the task copied it is a
/// conflict and is left as it is.
struct TaskApply: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "apply",
        abstract: "Apply reviewed changes of a sandbox task to its workspace folder, file by file.",
        discussion: """
            Name every file to apply, and the revision `task changes` printed. If any named file \
            conflicts with the folder (you changed it since the task copied it), nothing is applied \
            and your file stays as it is: leave that file out to apply the rest. A deleted file is \
            moved to the Trash.
            """
    )

    @Option(help: "The data folder the task was kept in (as given to `task run --data`).")
    var data: String

    @Option(help: "The revision printed by `task changes`: the review you looked at.")
    var revision: String

    @Argument(help: "The task's id.")
    var taskID: String

    @Argument(help: "The files to apply, as `task changes` lists them.")
    var paths: [String]

    func validate() throws {
        guard UUID(uuidString: taskID) != nil else { throw ValidationError("\(taskID) is not a task id.") }
        guard UUID(uuidString: revision) != nil else {
            throw ValidationError("\(revision) is not a revision.")
        }
        guard !paths.isEmpty else { throw ValidationError("Name the files to apply.") }
    }

    func run() async throws {
        let engine = try TaskConsole.reviewEngine(in: data)
        let report: ApplyReport
        do {
            report = try await engine.applyChanges(
                taskID: UUID(uuidString: taskID) ?? UUID(),
                revision: UUID(uuidString: revision) ?? UUID(),
                paths: paths
            )
        } catch {
            TaskConsole.note("error: " + ConsoleError.text(error))
            TaskConsole.note("Nothing was applied.")
            throw ExitCode.failure
        }
        for path in report.applied { print("applied   \(path)") }
        guard let failure = report.failure else { return }
        TaskConsole.note("error: " + ConsoleError.text(failure))
        for path in report.notApplied { TaskConsole.note("not applied: \(path)") }
        throw ExitCode.failure
    }
}

/// The message of an error, for the terminal.
enum ConsoleError {
    static func text(_ error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }
}

/// A line diff of one changed file for `task changes --diff` (`FileDiff`, shared with the app).
/// File text came out of a sandbox, so control characters are shown, not sent to the terminal.
enum ChangeDiff {
    static func lines(before: String?, after: String?) -> [String] {
        let diff = FileDiff(before: before, after: after)
        if let summary = diff.summary { return ["(\(summary))"] }
        return diff.lines.map {
            $0.kind == .hunk ? $0.rendered : String($0.rendered.prefix(2)) + visible($0.text)
        }
    }

    /// Control characters (an escape sequence could redraw the terminal) as `\u{..}`; tabs kept.
    static func visible(_ line: String) -> String {
        var text = ""
        for scalar in line.unicodeScalars {
            if scalar.value == 0x09
                || (scalar.value >= 0x20 && scalar.value != 0x7F && !(0x80...0x9F).contains(scalar.value))
            {
                text.unicodeScalars.append(scalar)
            } else {
                text += "\\u{\(String(scalar.value, radix: 16))}"
            }
        }
        return text
    }
}

/// Terminal helpers for the task commands. Progress goes to stderr; stdout carries only the answer.
enum TaskConsole {
    /// Capability names as typed; `web` means both web capabilities.
    static func capabilities(_ names: [String]) throws -> Set<Capability> {
        var out: Set<Capability> = []
        for name in names {
            if name == "web" {
                out.formUnion([.webSearch, .webFetch])
            } else if let capability = Capability(rawValue: name) {
                out.insert(capability)
            } else {
                throw ValidationError("Unknown capability \(name).")
            }
        }
        return out
    }

    static func stores(in data: String) throws -> EngineStores {
        let directory = URL(fileURLWithPath: data, isDirectory: true).standardizedFileURL
        // The app owns its folder: a second process there would mark the app's tasks interrupted.
        guard directory.path != MinionsStores.defaultDirectory(environment: [:]).standardizedFileURL.path
        else { throw ValidationError("--data cannot be the app's own data folder.") }
        return try MinionsStores.open(directory: directory)
    }

    /// An engine for `task changes` and `task apply`: the stores of an existing data folder and no
    /// model. Launch recovery is not run: these commands start no task, and must not interrupt one
    /// another process is running in the same folder.
    static func reviewEngine(in data: String) throws -> MinionsEngine {
        let directory = URL(fileURLWithPath: data, isDirectory: true).standardizedFileURL
        let database = directory.appendingPathComponent(MinionsStores.databaseName).path
        guard FileManager.default.fileExists(atPath: database) else {
            throw ValidationError("\(data) is not a data folder (as given to `task run --data`).")
        }
        return MinionsEngine(backend: StubBackend(), stores: try stores(in: data))
    }

    static func line(for file: ChangeFile) -> String {
        let kind = file.before == nil ? "added" : (file.after == nil ? "deleted" : "modified")
        return kind.padding(toLength: 10, withPad: " ", startingAt: 0) + file.path
            + (file.applied ? "  (applied)" : "")
    }

    /// After a task: says how many files it changed in its sandbox copy and how to review them.
    static func noteChanges(of task: TaskRecord, engine: MinionsEngine, data: String?) async {
        guard let review = try? await engine.changes(taskID: task.id) else { return }
        let count = review.files.filter { !$0.applied }.count
        for warning in review.warnings { note("warning: " + warning) }
        guard count > 0 else { return }
        if let data {
            note(
                "\(count) changed file(s) in the task's copy; the workspace folder is unchanged. "
                    + "Review: task changes --data \(data) \(task.id.uuidString.lowercased()) --diff"
            )
        } else {
            note(
                "\(count) changed file(s) in the task's copy; the workspace folder is unchanged. "
                    + "Run with --data <folder> to keep the task and review or apply its changes."
            )
        }
    }

    /// Tasks an earlier process left running or queued become interrupted; none restarts (ST-009).
    static func recover(_ engine: MinionsEngine) async throws {
        let report = try await engine.recoverAtLaunch()
        if !report.interruptedTasks.isEmpty {
            note("\(report.interruptedTasks.count) task(s) from an earlier run marked interrupted")
        }
    }

    /// Prints steps as they are stored, answers questions from the terminal, returns the settled task.
    static func follow(_ id: UUID, queue: TaskQueue, stores: EngineStores, verbose: Bool) async throws
        -> TaskRecord
    {
        var printed = 0
        while true {
            guard let detail = try await stores.tasks.detail(id: id) else {
                throw TaskStoreError.taskNotFound(id)
            }
            for step in detail.steps.dropFirst(printed) { show(step, verbose: verbose) }
            printed = detail.steps.count
            if detail.task.state.isTerminal { return detail.task }
            if detail.task.state == .waiting {
                FileHandle.standardError.write(Data("answer> ".utf8))
                let reply = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if reply.isEmpty {
                    note("no answer: cancelling")
                    try await queue.cancel(taskID: id)
                } else {
                    try await queue.answer(taskID: id, text: reply)
                }
                continue
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    /// Messages, subtasks and usage, then the answer on stdout; a task that did not complete exits 1.
    static func report(_ final: TaskRecord, stores: EngineStores) async throws {
        let names = Dictionary(
            try await stores.agents.agents().map { ($0.id, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        for message in try await stores.messages.sent(byTask: final.id) {
            note("message → \(names[message.recipientAgentID] ?? "?"): " + clip(message.text, 300))
        }
        for child in try await stores.tasks.children(of: final.id) {
            let result = child.finalAnswer ?? child.failureReason ?? ""
            note("subtask for \(names[child.agentID] ?? "?") \(child.state.rawValue): " + clip(result, 300))
        }
        let usage = final.usage
        note(
            "\(final.state.rawValue): \(usage.steps) turns, \(usage.toolCalls) tool calls, \(usage.tokens) tokens, "
                + String(format: "%.1fs", usage.wallClockSeconds)
        )
        switch final.state {
        case .completed:
            print(final.finalAnswer ?? "")
        default:
            // A task that did not complete is a failed run, not a usage error.
            note("The task ended \(final.state.rawValue): \(final.failureReason ?? "no reason recorded")")
            throw ExitCode.failure
        }
    }

    static func show(_ step: TaskStep, verbose: Bool) {
        let line: String
        switch step.kind {
        case .note:
            guard verbose else { return }
            line = "  [note] " + clip(step.content, 600)
        case .modelTurn:
            guard !step.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            line = "[\(step.sequence)] model: " + clip(step.content, 2_000)
        case .toolCall: line = "[\(step.sequence)] → \(step.toolName ?? "?") " + clip(step.content, 400)
        case .toolResult:
            line = "[\(step.sequence)] ← \(step.toolName ?? "?"): " + clip(step.content, 400)
        case .question: line = "[\(step.sequence)] question: " + step.content
        case .answer: line = "[\(step.sequence)] answer: " + step.content
        case .event: line = "[\(step.sequence)] note: " + clip(step.content, 600)
        }
        note(line)
    }

    /// The process's physical footprint (what Activity Monitor shows as Memory), in GB.
    static func residentGigabytes() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_073_741_824 : 0
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ⏎ ")
        return flat.count > limit ? String(flat.prefix(limit)) + " …" : flat
    }

    /// BUG-01 (D-111): agents paused in this data folder (the app's Safety Monitor) stay paused
    /// for the CLI too; it says so and stops rather than wait for a Resume it can't see.
    static func refuseWhilePaused(_ queue: TaskQueue) async throws {
        guard try await queue.restorePause() else { return }
        note(
            "error: all agents are paused in this data folder. Resume them in MLX-Minions (Safety Monitor) first."
        )
        throw ExitCode.failure
    }

    static func note(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }
}

/// D-096: the turns `--turn-lengths` saw, for the summary line.
final class TurnLog: Sendable {
    static let shared = TurnLog()
    private let reports = Mutex<[TurnReport]>([])

    func add(_ report: TurnReport) -> Int {
        reports.withLock {
            $0.append(report)
            return $0.count
        }
    }

    var summary: String {
        reports.withLock { all in
            TurnLengths(all.map(\.completionTokens), cap: all.map(\.limit).max() ?? TurnTokens.standard).line
                + "; \(all.filter(\.ranOutThinking).count) ran out while thinking"
        }
    }
}
