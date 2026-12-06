import ArgumentParser
import Foundation
import MinionsCore
import MinionsEngine
import MinionsMLX

/// Measures parallel generation (D-037): the same greedy prompts one at a time, then all at once,
/// across the named models (each `--per-model` times). Reports wall time, combined tokens per
/// second, and whether every parallel answer equals its one-at-a-time answer (temperature 0).
/// Exits non-zero if an answer differs or a generation fails.
struct CheckParallel: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "check-parallel",
        abstract: "Measure generations at once, across models and on one model."
    )

    @Option(help: "Models folder (default: $MINIONS_MODELS or ./models).")
    var root: String?

    @Option(help: "Model folder names, comma-separated (default: every model in the folder).")
    var models: String?

    @Option(help: "Generations per model in the parallel round.")
    var perModel = 1

    @Option(help: "Generations at once on one model.")
    var parallel = 4

    @Option(help: "Tokens per generation.")
    var tokens = 160

    func run() async throws {
        let folder = URL(
            fileURLWithPath: root ?? ProcessInfo.processInfo.environment["MINIONS_MODELS"] ?? "models"
        )
        let library = MLXModelLibrary(root: folder, defaultID: nil, idleUnload: nil, parallel: parallel)
        let everything = await library.installed().map(\.id)
        let ids = models.map { $0.split(separator: ",").map(String.init) } ?? everything
        guard !ids.isEmpty else { throw ValidationError("No models in \(folder.path).") }
        let prompts = [
            "List ten prime numbers and one fact about each.",
            "Explain how a hash table works, step by step.",
            "Describe the water cycle in detail.",
            "Write a short story about a lighthouse keeper.",
        ]
        var jobs: [(model: String, prompt: String)] = []
        for (m, id) in ids.enumerated() {
            for k in 0..<max(1, perModel) { jobs.append((id, prompts[(m + k) % prompts.count])) }
        }
        print(
            "models: \(ids.joined(separator: ", ")); \(jobs.count) generations, \(parallel) at once per model"
        )
        for id in ids {
            let started = Date()
            try await library.load(id)
            _ = try await Self.generate(library, id, "Reply with OK.", 8)  // warm-up
            print(String(format: "  loaded %@ in %.1fs", id, Date().timeIntervalSince(started)))
        }

        print("one at a time")
        var baseline: [String] = []
        var serialTokens = 0
        let serialStart = Date()
        for job in jobs {
            let r = try await Self.generate(library, job.model, job.prompt, tokens)
            baseline.append(r.text)
            serialTokens += r.tokens
        }
        let serial = Date().timeIntervalSince(serialStart)
        print(
            String(
                format: "  %.1fs, %d tokens, %.1f tok/s",
                serial,
                serialTokens,
                Double(serialTokens) / serial
            )
        )

        print("all at once")
        let parallelStart = Date()
        let results = await withTaskGroup(
            of: (Int, Result<(text: String, tokens: Int, seconds: Double), Error>).self
        ) {
            group in
            for (index, job) in jobs.enumerated() {
                group.addTask {
                    let t = Date()
                    do {
                        let r = try await Self.generate(library, job.model, job.prompt, tokens)
                        return (index, .success((r.text, r.tokens, Date().timeIntervalSince(t))))
                    } catch { return (index, .failure(error)) }
                }
            }
            var out: [(Int, Result<(text: String, tokens: Int, seconds: Double), Error>)] = []
            for await item in group { out.append(item) }
            return out.sorted { $0.0 < $1.0 }
        }
        let wall = Date().timeIntervalSince(parallelStart)
        var failures = 0
        var total = 0
        for (index, result) in results {
            switch result {
            case .success(let r):
                total += r.tokens
                let same = r.text == baseline[index]
                if !same { failures += 1 }
                print(
                    String(
                        format: "  %@ #%d: %d tokens in %.1fs (%.1f tok/s)%@",
                        jobs[index].model,
                        index,
                        r.tokens,
                        r.seconds,
                        Double(r.tokens) / r.seconds,
                        same ? "" : "  DIFFERS from one at a time"
                    )
                )
            case .failure(let error):
                failures += 1
                print("  \(jobs[index].model) #\(index): FAILED \(error.localizedDescription)")
            }
        }
        print(
            String(
                format: "  %.1fs, %d tokens, %.1f tok/s combined (%.2fx one at a time)",
                wall,
                total,
                Double(total) / wall,
                serial / wall
            )
        )
        if failures > 0 { throw ExitCode.failure }
    }

    static func generate(_ library: MLXModelLibrary, _ id: String, _ prompt: String, _ tokens: Int)
        async throws
        -> (text: String, tokens: Int)
    {
        let request = GenerationRequest(
            messages: [ChatMessage(role: .user, content: prompt)],
            maxTokens: tokens,
            temperature: 0,
            enableThinking: false,
            modelID: id
        )
        var text = ""
        var count = 0
        for try await event in library.generate(request) {
            switch event {
            case .text(let t), .reasoning(let t): text += t
            case .finished(let stats): count = stats.completionTokens
            default: break
            }
        }
        return (text, count)
    }
}
