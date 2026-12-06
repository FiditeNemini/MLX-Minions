import Foundation
import MinionsCore
import MinionsTelemetry
import Synchronization

/// One side of a comparison: a model and how it samples.
public struct BenchConfig: Sendable {
    public var label: String
    public var model: any ChatModel
    public var maxTokens: Int
    public var temperature: Double
    /// `false` asks the chat template to skip reasoning for every request of this side (model-only
    /// cases and loop turns); nil leaves the template's default. Shown in the report's configs.
    public var enableThinking: Bool?
    /// p8-tuner (RT-005): a model profile's settings for this side. Set values override
    /// `maxTokens` and `temperature`, add sampling, and the prompt addition follows the system
    /// prompt; loop cases run with them as the task's model profile.
    public var settings: GenerationSettings?

    public init(
        label: String,
        model: any ChatModel,
        maxTokens: Int = 8192,
        temperature: Double = 0.6,
        enableThinking: Bool? = nil,
        settings: GenerationSettings? = nil
    ) {
        self.settings = settings
        self.label = label
        self.model = model
        self.maxTokens = maxTokens
        self.temperature = temperature
        self.enableThinking = enableThinking
    }

    /// "label: model", plus the thinking setting when one is set, so results are attributable.
    var description: String {
        let thinking = enableThinking.map { " (thinking \($0 ? "on" : "off"))" } ?? ""
        return "\(label): \(model.modelName)\(thinking)"
    }
}

/// A case the suite holds but this build can't run yet, and why.
public struct SkippedCase: Sendable, Equatable, Codable {
    public var name: String
    public var needs: String
}

public struct BenchReport: Sendable, Codable {
    public var suite: String
    public var repeats: Int
    /// "label: model" per configuration.
    public var configs: [String]
    public var runs: [CaseRun]
    public var skipped: [SkippedCase]
    public var summaries: [ConfigSummary]
    /// B against A, with two configurations.
    public var verdict: Verdict?
}

public enum BenchError: Error, LocalizedError, Equatable {
    case nothingToRun(suite: String)
    case badConfigs(Int)

    public var errorDescription: String? {
        switch self {
        case .nothingToRun(let suite):
            "Suite \"\(suite)\" has no case this build can run (unknown name, or every case needs tools that arrive in a later phase)."
        case .badConfigs(let n): "A benchmark compares one or two configurations, not \(n)."
        }
    }
}

/// Runs a suite against one configuration, or A against B. Each configuration gets a warm-up
/// request first so model loading stays out of the timings, then cases alternate between A and B
/// so drift affects both equally. Cases run one at a time: the in-process model is single-flight,
/// so there is no "cases at once" throughput mode as in Minions.
///
/// A model-only case runs as one generation with no tools, as in Phase 1, so its numbers stay
/// comparable. A case that needs the workspace or messaging tools (`needsLoop`) runs as a real task
/// through `AgentLoop` when `stores` is given: fresh stores per run, the case's files in a
/// temporary folder, grants for exactly what the case needs. A sandbox case also needs `sandbox`:
/// its files are copied into a real sandbox, the model works there with `run_command` and
/// `write_file`, and the check reads the sandbox's files back. A web case also needs `web`: the
/// task gets `webSearch` and `webFetch` with the web switch on for that task only.
public struct BenchRunner: Sendable {
    public var configs: [BenchConfig]
    public var suite: String
    public var repeats: Int
    public var systemPrompt =
        "You are a helpful, precise assistant. Follow the user's formatting instructions exactly."
    /// Makes an empty store set for one loop case (the composition root passes in-memory stores).
    /// Nil: loop cases are skipped.
    public var stores: (@Sendable () throws -> EngineStores)?
    /// Where sandbox cases run. Nil: they are skipped.
    public var sandbox: (any SandboxRuntime)?
    /// How web cases reach the web (WebKit through the egress proxy). Nil: they are skipped.
    public var web: (any WebFetching)?

    public init(
        configs: [BenchConfig],
        suite: String,
        repeats: Int,
        stores: (@Sendable () throws -> EngineStores)? = nil,
        sandbox: (any SandboxRuntime)? = nil,
        web: (any WebFetching)? = nil
    ) {
        self.configs = configs
        self.suite = suite
        self.repeats = max(1, repeats)
        self.stores = stores
        self.sandbox = sandbox
        self.web = web
    }

    /// Why this runner cannot run a case, or nil when it can.
    public func blocker(for benchCase: BenchCase) -> String? {
        guard stores != nil, benchCase.needsLoop else { return benchCase.blocker }
        if benchCase.web && web == nil { return "web tools" }
        return benchCase.sandboxed && sandbox == nil ? "sandbox" : nil
    }

    /// `started` hears of each run before it starts: the case's name, its place (1-based) and how
    /// many runs there are in all (UAT 24 Nov: a slow case no longer looks like a hang).
    /// `progress` sees each run as it finishes, with the visible output (for verbose logs; the
    /// report itself stays content-free).
    public func run(
        progress: (@Sendable (CaseRun, String) -> Void)? = nil,
        started: (@Sendable (String, Int, Int) -> Void)? = nil
    ) async throws -> BenchReport {
        guard (1...2).contains(configs.count) else { throw BenchError.badConfigs(configs.count) }
        // A runtime whose service is down can't run a case: it is skipped, not run until its step
        // limit on a sandbox that never starts (3 Dec: the app always passes its runtime).
        if let sandbox, case .unavailable = await sandbox.availability() {
            var runner = self
            runner.sandbox = nil
            return try await runner.run(progress: progress, started: started)
        }
        let cases = BenchCase.suite(suite)
        let runnable = cases.filter { blocker(for: $0) == nil }
        guard !runnable.isEmpty else { throw BenchError.nothingToRun(suite: suite) }

        for config in configs {
            try Task.checkCancellation()
            _ = try await generate(config, prompt: "Reply with OK.", maxTokens: 64, warmUp: true)
        }

        EngineTelemetry.record(
            .benchmarks,
            "suite_started",
            fields: [
                "suite": .string(suite), "repeats": EngineTelemetry.int(repeats),
                "cases": EngineTelemetry.int(runnable.count),
                "skipped": EngineTelemetry.int(cases.count - runnable.count),
                "configs": .string(configs.map(\.description).joined(separator: " | ")),
            ]
        )
        var runs: [CaseRun] = []
        for repeatIndex in 0..<repeats {
            for (caseIndex, benchCase) in runnable.enumerated() {
                for (configIndex, config) in configs.enumerated() {
                    try Task.checkCancellation()
                    started?(benchCase.name, runs.count + 1, repeats * runnable.count * configs.count)
                    let (run, output) = await measure(
                        benchCase,
                        config: config,
                        index: configIndex,
                        repeatIndex: repeatIndex,
                        batch: repeatIndex * runnable.count + caseIndex
                    )
                    // A case cut short by Stop is no result (UAT 24 Nov: it was saved as a fail).
                    try Task.checkCancellation()
                    EngineTelemetry.record(
                        .benchmarks,
                        "case",
                        fields: [
                            "suite": .string(suite), "case": .string(run.name),
                            "config": EngineTelemetry.int(run.config),
                            "repeat": EngineTelemetry.int(run.repeat), "pass": .bool(run.pass),
                            "error": EngineTelemetry.text(run.error ?? ""),
                            "wallMS": EngineTelemetry.int(run.wallMS),
                            "toolCalls": EngineTelemetry.int(run.toolCalls),
                            "completionTokens": EngineTelemetry.int(run.completionTokens ?? 0),
                            "output": EngineTelemetry.text(output, limit: EngineTelemetry.contentLimit),
                        ]
                    )
                    runs.append(run)
                    progress?(run, output)
                }
            }
        }
        let summaries = configs.indices.map { BenchStats.summarise(runs, config: $0) }
        return BenchReport(
            suite: suite,
            repeats: repeats,
            configs: configs.map(\.description),
            runs: runs,
            skipped: cases.compactMap { c in blocker(for: c).map { SkippedCase(name: c.name, needs: $0) } },
            summaries: summaries,
            verdict: configs.count == 2 ? BenchStats.compare(runs, byBatch: false) : nil
        )
    }

    private struct Generation {
        var output = ""
        var toolCalls: [String] = []
        var firstToken: Duration?
        var stats: GenerationStats?
        /// D-096: completion tokens per model turn.
        var turnTokens: [Int] = []
    }

    private func generate(_ config: BenchConfig, prompt: String, maxTokens: Int, warmUp: Bool = false)
        async throws -> Generation
    {
        let s = config.settings ?? GenerationSettings()
        let system = s.prompt.isEmpty ? systemPrompt : systemPrompt + "\n\n" + s.prompt
        let request = GenerationRequest(
            messages: [
                ChatMessage(role: .system, content: system), ChatMessage(role: .user, content: prompt),
            ],
            maxTokens: warmUp ? maxTokens : (s.maxTokens ?? maxTokens),
            temperature: s.temperature ?? config.temperature,
            sampling: Sampling(
                topP: s.topP,
                topK: s.topK,
                minP: s.minP,
                repetitionPenalty: s.repetitionPenalty
            ),
            enableThinking: config.enableThinking
        )
        let clock = ContinuousClock()
        let start = clock.now
        var result = Generation()
        for try await event in config.model.generate(request) {
            switch event {
            case .text(let text):
                result.firstToken = result.firstToken ?? start.duration(to: clock.now)
                result.output += text
            case .reasoning:
                result.firstToken = result.firstToken ?? start.duration(to: clock.now)
            case .toolCall(let call):
                result.toolCalls.append(call.name)
            case .waitingForModel, .malformedToolCall: break
            case .finished(let stats):
                result.stats = stats
                result.turnTokens.append(stats.completionTokens)
            }
        }
        return result
    }

    private func measure(
        _ benchCase: BenchCase,
        config: BenchConfig,
        index: Int,
        repeatIndex: Int,
        batch: Int
    ) async -> (CaseRun, String) {
        let clock = ContinuousClock()
        let start = clock.now
        var generation = Generation()
        var transcript = BenchTranscript(output: "")
        var failure: String?
        do {
            if benchCase.needsLoop, let stores {
                (generation, transcript, failure) = try await runTask(
                    benchCase,
                    config: config,
                    stores: stores()
                )
            } else {
                generation = try await generate(config, prompt: benchCase.prompt, maxTokens: config.maxTokens)
                transcript = BenchTranscript(output: generation.output, toolCalls: generation.toolCalls)
            }
        } catch {
            // Short and content-free: the error's description, capped.
            failure = String(error.localizedDescription.prefix(200))
        }
        let wallMS = Self.ms(start.duration(to: clock.now))
        let firstTokenMS = generation.firstToken.map(Self.ms)
        let decodeMS =
            generation.stats?.decodeSeconds.map { Int(($0 * 1000).rounded()) }
            ?? wallMS - (firstTokenMS ?? 0)
        let pass = failure == nil && BenchCase.check(benchCase.name, transcript)
        let run = CaseRun(
            name: benchCase.name,
            taskType: benchCase.taskType,
            holdOut: benchCase.holdOut,
            config: index,
            repeat: repeatIndex,
            pass: pass,
            error: failure,
            wallMS: wallMS,
            firstTokenMS: firstTokenMS,
            completionTokens: generation.stats?.completionTokens,
            decodeMS: decodeMS,
            toolCalls: generation.toolCalls.count,
            batch: batch,
            batchMS: wallMS,
            turnTokens: generation.turnTokens
        )
        return (run, generation.output)
    }

    // MARK: Loop cases

    /// Minions' agent ids in the suite ("agent-atlas") ↔ the agent names used here ("Atlas").
    static func agentName(_ benchID: String) -> String {
        benchID.replacingOccurrences(of: "agent-", with: "").capitalized
    }

    static func benchID(_ name: String) -> String { "agent-" + name.lowercased() }

    /// One case as a real task: agent, grants, workspace folder, the loop, then what it left behind.
    private func runTask(
        _ benchCase: BenchCase,
        config: BenchConfig,
        stores: EngineStores
    ) async throws -> (Generation, BenchTranscript, String?) {
        var grants: Set<Capability> = []
        if benchCase.readWorkspace { grants.insert(.workspaceRead) }
        if benchCase.agent != nil { grants.insert(.messaging) }
        if benchCase.sandboxed { grants.insert(.sandbox) }
        if benchCase.web { grants.formUnion([.webSearch, .webFetch]) }

        // The suite's two agents; the case runs as its own, or as Atlas.
        var agents: [String: AgentProfile] = [:]
        for name in ["Atlas", "Scout"] {
            let agent = AgentProfile(name: name, instructions: systemPrompt, allowedCapabilities: grants)
            try await stores.agents.saveAgent(agent)
            agents[name] = agent
        }
        guard let runner = agents[benchCase.agent.map(Self.agentName) ?? "Atlas"] else {
            throw TaskStoreError.invalid("The suite names an agent this runner does not create.")
        }

        var workspace: URL?
        if benchCase.readWorkspace || (benchCase.sandboxed && !benchCase.files.isEmpty) {
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("minions-bench-\(UUID().uuidString)", isDirectory: true)
            for (path, content) in benchCase.files {
                let file = folder.appendingPathComponent(path)
                try FileManager.default.createDirectory(
                    at: file.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try Data(content.utf8).write(to: file)
            }
            workspace = folder
        }
        defer { if let workspace { try? FileManager.default.removeItem(at: workspace) } }

        let meter = MeteredModel(config.model)
        // The side's settings are the task's model profile (bench tasks are General).
        if let settings = config.settings {
            _ = try await stores.modelProfiles.save(
                ModelProfile(
                    model: meter.modelName,
                    taskType: .general,
                    settings: settings,
                    note: config.label
                )
            )
        }
        var tools: [any ToolHandler] =
            WorkspaceTools.all + [AskUserTool()] + ArtifactTools.all(stores: stores)
            + MessagingTools.all(stores: stores)
        // What the task left in its sandbox, read out just before the sandbox is destroyed.
        let left = Mutex<[String: String]>([:])
        let sessions = (benchCase.sandboxed ? sandbox : nil).map { runtime in
            SandboxSessions(runtime: runtime) { _, sandbox in
                let files = await SandboxSessions.textFiles(in: sandbox)
                left.withLock { $0 = files }
            }
        }
        if let sessions { tools = SandboxTools.all(sessions: sessions) + tools }
        var webSessions: WebSessions?
        if benchCase.web, let web {
            let opened = WebSessions(fetcher: web, audit: stores.audit)
            await opened.setEnabled(true)
            tools += WebTools.all(sessions: opened, audit: stores.audit)
            webSessions = opened
        }
        let loop = AgentLoop(
            stores: stores,
            model: meter,
            tools: ToolRegistry(tools),
            options: AgentLoopOptions(
                maxTokens: config.maxTokens,
                temperature: config.temperature,
                enableThinking: config.enableThinking
            ),
            sandboxes: sessions,
            webSessions: webSessions
        )
        let task = try await stores.lifecycle.create(
            NewTask(agentID: runner.id, request: benchCase.prompt, grants: grants, workspace: workspace),
            by: .system
        )
        let done = try await loop.run(taskID: task.id)
        // A task that stopped to ask the user still holds its sandbox.
        await sessions?.closeAll()
        await webSessions?.closeAll()

        let steps = try await stores.tasks.detail(id: task.id)?.steps ?? []
        let names = Dictionary(
            agents.values.map { ($0.id, Self.benchID($0.name)) },
            uniquingKeysWith: { a, _ in a }
        )
        let sent = try await stores.messages.sent(byTask: task.id)
        let transcript = BenchTranscript(
            output: done.finalAnswer ?? "",
            toolCalls: steps.filter { $0.kind == .toolCall }.compactMap(\.toolName),
            toolResults: steps.filter { $0.kind == .toolResult }.map(\.content),
            files: left.withLock { $0 },
            messages: sent.map {
                (names[$0.senderAgentID] ?? "", names[$0.recipientAgentID] ?? "", $0.text)
            }
        )
        var generation = meter.totals
        generation.output = transcript.output
        generation.toolCalls = transcript.toolCalls
        // Content-free: a state, or the loop's own fixed reasons.
        let failure: String? =
            switch done.state {
            case .completed: nil
            case .waiting: "the task stopped to ask the user"
            default: String((done.failureReason ?? done.state.rawValue).prefix(200))
            }
        return (generation, transcript, failure)
    }

    /// Passes generations through, adding up what the task's turns cost.
    private final class MeteredModel: ChatModel {
        private let base: any ChatModel
        private let clock = ContinuousClock()
        private let start: ContinuousClock.Instant
        private let state = Mutex(Generation())

        init(_ base: any ChatModel) {
            self.base = base
            self.start = clock.now
        }

        var modelName: String { base.modelName }
        var totals: Generation { state.withLock { $0 } }

        func contextWindow(for modelID: String?) async -> Int? { await base.contextWindow(for: modelID) }

        func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
            let stream = base.generate(request)
            return AsyncThrowingStream { continuation in
                let task = Task {
                    do {
                        for try await event in stream {
                            self.count(event)
                            continuation.yield(event)
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }

        private func count(_ event: GenerationEvent) {
            let elapsed = start.duration(to: clock.now)
            state.withLock { total in
                switch event {
                case .waitingForModel: break
                case .text, .reasoning, .toolCall, .malformedToolCall:
                    total.firstToken = total.firstToken ?? elapsed
                case .finished(let stats):
                    total.turnTokens.append(stats.completionTokens)
                    var sum = total.stats ?? GenerationStats(promptTokens: 0, completionTokens: 0)
                    sum.promptTokens += stats.promptTokens
                    sum.completionTokens += stats.completionTokens
                    if let seconds = stats.decodeSeconds {
                        sum.decodeSeconds = (sum.decodeSeconds ?? 0) + seconds
                    }
                    if let seconds = stats.promptSeconds {
                        sum.promptSeconds = (sum.promptSeconds ?? 0) + seconds
                    }
                    total.stats = sum
                }
            }
        }
    }

    static func ms(_ d: Duration) -> Int {
        Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000)
    }
}

extension BenchReport {
    /// Track A (BUG-06): what a finished run puts in the audit log. Counts only: never a prompt,
    /// an answer or an error's text. `notRun` counts cases that failed before the model ran.
    public static func auditDetail(_ report: BenchReport) throws -> AuditDetail {
        let passed = report.runs.filter(\.pass).count
        let notRun = report.runs.filter { $0.error != nil }.count
        return try AuditDetail([
            "suite": .string(report.suite),
            "runs": .int(Int64(report.runs.count)),
            "passed": .int(Int64(passed)),
            "failed": .int(Int64(report.runs.count - passed)),
            "notRun": .int(Int64(notRun)),
            "skipped": .int(Int64(report.skipped.count)),
        ])
    }
}
