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

    @Flag(help: "Require every parallel answer to equal its one-at-a-time answer exactly.")
    var exact = false

    @Flag(help: "Also send one image request to the first model while the text round runs (D-038).")
    var withImage = false

    @Flag(help: "Cancel the first generation of the parallel round after 1.5 s (D-038: its row leaves).")
    var cancelFirst = false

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
        // D-038: an image turn while text rows decode: it takes the single path beside the batch.
        let imageTask: Task<String, Never>? =
            withImage
            ? Task { [first = ids[0]] in
                let started = Date()
                do {
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
                        "minions-batch-image.png"
                    )
                    try VisionCheck.testImage(number: 47, word: "harbour", to: url)
                    let request = GenerationRequest(
                        messages: [
                            ChatMessage(
                                role: .user,
                                content: "What number and what word are in this image? One short sentence.",
                                images: [
                                    ChatImage(
                                        file: url,
                                        mediaType: "image/png",
                                        width: 512,
                                        height: 512,
                                        source: "attached"
                                    )
                                ]
                            )
                        ],
                        maxTokens: 300,
                        temperature: 0,
                        enableThinking: false,
                        modelID: first
                    )
                    var text = ""
                    for try await event in library.generate(request) {
                        switch event {
                        case .text(let t), .reasoning(let t): text += t
                        default: break
                        }
                    }
                    let saw = ["47", "harbour"].filter { text.lowercased().contains($0) }
                    return String(
                        format: "  image request: %.1fs, saw %d/2: %@",
                        Date().timeIntervalSince(started),
                        saw.count,
                        text.trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                } catch {
                    return "  image request FAILED: \(error.localizedDescription)"
                }
            }
            : nil
        let results = await withTaskGroup(
            of: (Int, Result<(text: String, tokens: Int, seconds: Double), Error>).self
        ) {
            group in
            for (index, job) in jobs.enumerated() {
                group.addTask {
                    let t = Date()
                    let work = Task {
                        try await Self.generate(library, job.model, job.prompt, tokens)
                    }
                    if cancelFirst && index == 0 {
                        Task {
                            try? await Task.sleep(for: .milliseconds(1500))
                            work.cancel()
                        }
                    }
                    do {
                        let r = try await work.value
                        return (index, .success((r.text, r.tokens, Date().timeIntervalSince(t))))
                    } catch {
                        if cancelFirst && index == 0 {
                            print(
                                String(
                                    format: "  #0 cancelled; it ended %.1fs after starting",
                                    Date().timeIntervalSince(t)
                                )
                            )
                            return (index, .success(("", 0, Date().timeIntervalSince(t))))
                        }
                        return (index, .failure(error))
                    }
                }
            }
            var out: [(Int, Result<(text: String, tokens: Int, seconds: Double), Error>)] = []
            for await item in group { out.append(item) }
            return out.sorted { $0.0 < $1.0 }
        }
        let wall = Date().timeIntervalSince(parallelStart)
        if let image = await imageTask?.value { print(image) }
        var failures = 0
        var total = 0
        for (index, result) in results {
            switch result {
            case .success(let r) where cancelFirst && index == 0:
                print("  \(jobs[index].model) #0: cancelled after \(r.tokens) tokens")
            case .success(let r):
                total += r.tokens
                // D-038: batched greedy answers are not bit-identical to one at a time; within
                // tolerance they open the same way and are of similar length.
                let same = r.text == baseline[index]
                let close = same || (!exact && Self.close(r.text, baseline[index]))
                if !close { failures += 1 }
                let common = zip(r.text, baseline[index]).prefix { $0 == $1 }.count
                print(
                    String(
                        format: "  %@ #%d: %d tokens in %.1fs (%.1f tok/s)%@",
                        jobs[index].model,
                        index,
                        r.tokens,
                        r.seconds,
                        Double(r.tokens) / r.seconds,
                        same
                            ? ""
                            : close
                                ? "  differs after \(common) characters (within tolerance)"
                                : "  DIFFERS from one at a time (after \(common) characters)"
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

    static let separator = "\u{1}"

    /// D-038: within tolerance, for batched greedy output that is not bit-identical. Neither is
    /// empty and their lengths (answer plus thinking) are within half of each other; the answers
    /// open the same way (24 characters) when both have one. Thinking is not compared word for
    /// word: a thinking model can open it differently at a near-tie and still answer the same.
    static func close(_ a: String, _ b: String) -> Bool {
        func parts(_ s: String) -> (answer: String, thinking: String) {
            let split = s.components(separatedBy: separator)
            return (split[0], split.count > 1 ? split[1] : "")
        }
        let (x, y) = (parts(a), parts(b))
        let (lx, ly) = (x.answer.count + x.thinking.count, y.answer.count + y.thinking.count)
        guard lx > 0, ly > 0, Double(min(lx, ly)) >= 0.5 * Double(max(lx, ly)) else { return false }
        if !x.answer.isEmpty && !y.answer.isEmpty {
            return x.answer.trimmingCharacters(in: .whitespacesAndNewlines).prefix(24)
                == y.answer.trimmingCharacters(in: .whitespacesAndNewlines).prefix(24)
        }
        return x.answer.isEmpty == y.answer.isEmpty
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
        var reasoning = ""
        var count = 0
        for try await event in library.generate(request) {
            switch event {
            case .text(let t): text += t
            case .reasoning(let t): reasoning += t
            case .finished(let stats): count = stats.completionTokens
            default: break
            }
        }
        // The answer, then the thinking after a separator (`close` compares them apart).
        return (text + separator + reasoning, count)
    }
}
