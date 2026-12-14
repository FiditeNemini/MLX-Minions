import ArgumentParser
import Foundation
import MinionsContainer
import MinionsCore
import MinionsEngine
import MinionsMLX
import MinionsStore
import MinionsWeb

/// Minions' benchmark suites (RT-004) on the MLX model, optionally against an OpenAI-compatible
/// server on this Mac (the llama-server baseline). Workspace, messaging and sandbox cases run as
/// real tasks through the agent loop; sandbox cases need Apple Container and the toolchain image,
/// and are listed as skipped (with the reason) when those are missing. Web cases (only in the
/// "web" suite or by name, since they reach the internet) run with WebKit through the egress proxy.
struct Bench: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Run the benchmark suite on the MLX model (A), optionally against a local server (B).",
        discussion: """
            Suites: all, general, code, research, writing, web, or one case name. The endpoint's \
            API key, if it needs one, is read from MINIONS_BENCH_API_KEY.
            """
    )

    @Option(
        help:
            "SearXNG answers web_search in web cases: `managed` (the app's own, a container on 127.0.0.1) or your own instance's address (e.g. http://127.0.0.1:8888)."
    )
    var searxng: String?

    @Option(help: "Suite or case name.")
    var suite = "all"

    @Option(help: "Times each case runs per configuration.")
    var repeats = 1

    @Option(help: "Maximum tokens per case (reasoning included).")
    var maxTokens = 8192

    @Option(help: "Sampling temperature.")
    var temperature = 0.6

    @Option(help: "MLX model folder for A (default: the first model under $MINIONS_MODELS or ./models).")
    var model: String?

    @Option(help: "OpenAI-compatible base URL on this Mac, e.g. http://127.0.0.1:8080/v1 (adds B).")
    var endpoint: String?

    @Option(help: "Model id the endpoint serves.")
    var endpointModel = "default"

    @Flag(help: "Benchmark only the endpoint (no MLX model).")
    var endpointOnly = false

    @Flag(
        help:
            "Ask the MLX model's chat template to skip reasoning (enable_thinking off) for every request, model-only and agent-loop cases. Applies to the MLX side only; the endpoint ignores it."
    )
    var noThinking = false

    @Option(
        help:
            "EXPERIMENTAL (D-140): Qwen4 recurrent-depth sidecar folder (e.g. mlx/default_t3). The MLX model then runs on our own Qwen4 forward."
    )
    var loop: String?

    @Option(help: "With --loop: core passes, 1 (stock, same forward) or the bundle's own depth.")
    var loopPasses: Int?

    @Option(help: "Write the full report as JSON to this file.")
    var json: String?

    @Flag(help: "Print each case's answer.")
    var verbose = false

    func validate() throws {
        if endpointOnly && endpoint == nil { throw ValidationError("--endpoint-only needs --endpoint.") }
        if noThinking && endpointOnly {
            throw ValidationError("--no-thinking applies to the MLX model, not --endpoint-only.")
        }
        if loop != nil && endpointOnly { throw ValidationError("--loop applies to the MLX model.") }
        if loopPasses != nil && loop == nil { throw ValidationError("--loop-passes needs --loop.") }
        guard repeats >= 1, maxTokens >= 1 else {
            throw ValidationError("--repeats and --max-tokens must be positive.")
        }
    }

    @Option(help: "Generations at once on the model (D-038: above 1, text goes through the batch driver).")
    var parallel = 1

    @Option(
        help:
            "Run this many copies of the suite at the same time on the one loaded model (D-038: real agent tasks at once, as in the app)."
    )
    var concurrent = 1

    func run() async throws {
        var configs: [BenchConfig] = []
        if !endpointOnly {
            let directory = try resolveModel(model)
            let chat = MLXChatModel(directory: directory)
            chat.setParallel(parallel)  // D-038: >1 decodes through the batch driver
            if let loop {
                let folder = URL(fileURLWithPath: loop)
                let passes = try loopPasses ?? Qwen4LoopAdapter.passes(in: folder)
                note("depth loop: \(passes) pass(es), \(folder.lastPathComponent) (experimental)")
                await chat.useDepthLoop(folder: folder, passes: passes)
            }
            note("loading \(directory.lastPathComponent)")
            try await chat.load()
            configs.append(
                BenchConfig(
                    label: "A",
                    model: chat,
                    maxTokens: maxTokens,
                    temperature: temperature,
                    enableThinking: noThinking ? false : nil
                )
            )
        }
        if let endpoint {
            let server = try OpenAIEndpointModel(
                endpoint: endpoint,
                model: endpointModel,
                apiKey: ProcessInfo.processInfo.environment["MINIONS_BENCH_API_KEY"]
            )
            configs.append(
                BenchConfig(
                    label: configs.isEmpty ? "A" : "B",
                    model: server,
                    maxTokens: maxTokens,
                    temperature: temperature
                )
            )
        }

        // Sandbox cases run in real offline containers, one per case run. Never on the host: with
        // no runtime they are skipped.
        var sandbox: (any SandboxRuntime)?
        if BenchCase.suite(suite).contains(where: \.sandboxed) {
            let runtime = AppleContainerSandbox()
            switch await runtime.availability() {
            case .available(let version):
                sandbox = runtime
                note("sandbox: Apple Container \(version), image \(runtime.configuration.imageDescription)")
            case .unavailable(let reason):
                note("sandbox cases skipped: \(reason)")
            }
        }

        // Web cases reach the internet, only through the egress proxy, with the web switch on for
        // their own task. They run only when asked for (the "web" suite or a case by name).
        var web: WebKitFetcher?
        if BenchCase.suite(suite).contains(where: \.web) {
            let search: SearchChoice
            do { search = try SearchChoice.parse(searxng: searxng) } catch {
                throw ValidationError("--searxng: `managed`, or " + SearXNG.usage + ".")
            }
            web = WebKitFetcher(search: search)
            note(
                "web: WebKit through the egress proxy (Google Public DNS); search: \(searxng.map { $0 == SearchChoice.managedKeyword ? "the app's own SearXNG" : "SearXNG at \($0)" } ?? "DuckDuckGo"); web cases reach the internet"
            )
        }

        // Workspace, messaging and sandbox cases run as real tasks through the agent loop, each on
        // its own in-memory stores: nothing is saved and the app's data is never touched.
        let runner = BenchRunner(
            configs: configs,
            suite: suite,
            repeats: repeats,
            stores: { try MinionsStores.inMemory() },
            sandbox: sandbox,
            web: web
        )
        let runnable = BenchCase.suite(suite).filter { runner.blocker(for: $0) == nil }.count
        note(
            "suite \(suite): \(runnable) case(s) × \(repeats) repeat(s) × \(configs.count) configuration(s), after a warm-up request each"
        )
        let labels = configs.map(\.label)
        let verbose = self.verbose
        let copies = max(1, concurrent)
        let progress: @Sendable (CaseRun, String) -> Void = { run, output in
            let tps =
                run.completionTokens.map { tokens in
                    run.decodeMS > 0
                        ? String(format: "%.1f tok/s", Double(tokens) * 1000 / Double(run.decodeMS)) : "-"
                } ?? "-"
            print(
                "\(labels[run.config]) \(run.pass ? "PASS" : "FAIL") \(run.name)\(run.holdOut ? " (hold-out)" : "")"
                    + " \(String(format: "%.1fs", Double(run.wallMS) / 1000))"
                    + " first token \(run.firstTokenMS.map { "\($0) ms" } ?? "-")"
                    + " \(run.completionTokens.map(String.init) ?? "-") tok \(tps)"
                    + (run.error.map { " error: \($0)" } ?? "")
            )
            if verbose {
                print(
                    "  > "
                        + output.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(
                            of: "\n",
                            with: "\n  > "
                        )
                )
            }
            fflush(stdout)
        }
        let started = Date()
        let reports = try await withThrowingTaskGroup(of: (Int, BenchReport).self) { group in
            for copy in 0..<copies { group.addTask { (copy, try await runner.run(progress: progress)) } }
            var out: [(Int, BenchReport)] = []
            for try await item in group { out.append(item) }
            return out.sorted { $0.0 < $1.0 }.map(\.1)
        }
        let wall = Date().timeIntervalSince(started)
        await web?.stopAll()
        let report = reports[0]
        if copies > 1 {
            let passes = reports.flatMap(\.summaries).reduce(0) { $0 + $1.passes }
            let runs = reports.flatMap(\.summaries).reduce(0) { $0 + $1.runs }
            print("")
            print(
                String(
                    format: "concurrent: %d copies at once, %d/%d passed, wall %.1fs (all copies)",
                    copies,
                    passes,
                    runs,
                    wall
                )
            )
        } else {
            print(String(format: "\nwall %.1fs", wall))
        }

        print("")
        for (config, summary) in zip(report.configs, report.summaries) {
            print(
                "\(config): \(summary.passes)/\(summary.runs) passed, hold-out \(summary.holdOutPasses)/\(summary.holdOutRuns),"
                    + " median \(summary.medianWallMS.map { String(format: "%.1fs", Double($0) / 1000) } ?? "-"),"
                    + " first token \(summary.medianFirstTokenMS.map { "\($0) ms" } ?? "-"),"
                    + " decode \(summary.tokensPerSecond.map { String(format: "%.1f tok/s", $0) } ?? "-")"
            )
        }
        // D-096: how long each model turn ran against the limit.
        for (index, config) in report.configs.enumerated() {
            let tokens = report.runs.filter { $0.config == index }.flatMap { $0.turnTokens ?? [] }
            print("\(config) turn lengths: \(TurnLengths(tokens, cap: maxTokens).line)")
        }
        if let verdict = report.verdict { print("verdict: \(verdict.overall). \(verdict.explanation)") }
        if !report.skipped.isEmpty {
            print(
                "skipped: "
                    + report.skipped.map { "\($0.name) [\($0.needs)]" }.joined(separator: ", ")
            )
        }
        if let json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(report).write(to: URL(fileURLWithPath: json))
            note("report written to \(json)")
        }
    }

    private func note(_ text: String) {
        FileHandle.standardError.write(Data("\(text)\n".utf8))
    }
}
