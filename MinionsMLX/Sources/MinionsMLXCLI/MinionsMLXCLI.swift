import ArgumentParser
import Foundation
import MinionsContainer
import MinionsCore
import MinionsEngine
import MinionsMLX

@main
struct MinionsMLXCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "minions-mlx",
        abstract:
            "MLX-linked Minions tools: smoke, ask, task, bench, model, check-queue, check-sandbox. serve comes later.",
        subcommands: [
            Smoke.self, Ask.self, TaskCommand.self, Bench.self, Model.self, CheckQueue.self,
            CheckSandbox.self, CheckWeb.self, CheckExit.self, WebCorpus.self, CheckParallel.self,
            CheckToolset.self,
            Tune.self, Lessons.self, ImageHealthCommand.self, ObserveCommand.self, CheckPrefixCache.self,
            CheckVision.self,
            CheckLoop.self, CheckBatch.self,
            CheckContext.self, ACPCommand.self,
        ]
    )
}

/// Release builds run this from inside the signed bundle (Scripts/release.sh).
struct Smoke: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Check MLX (Metal) and Apple Container.")

    func run() async throws {
        let value = MLXSmoke.run()
        guard value == 30 else { throw ValidationError("MLX smoke returned \(value), expected 30") }
        print("mlx: ok (sum of squares = \(value))")
        print("apple container: \(AppleContainerSandbox().isInstalled ? "installed" : "not installed")")
    }
}

/// One prompt to the real model, streamed. `--tools` offers the built-in tool contracts so tool-call
/// parsing can be checked; calls are printed, never executed.
struct Ask: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Ask the MLX model one question.")

    @Option(help: "Model folder (default: the first model under $MINIONS_MODELS or ./models).")
    var model: String?

    @Flag(help: "Offer the built-in tools and print any tool calls.")
    var tools = false

    @Option(help: "Maximum tokens to generate.")
    var maxTokens = 1024

    @Argument(help: "The question.")
    var prompt: String

    func run() async throws {
        let directory = try resolveModel(model)
        // MLX folders and GGUF folders (D-039, on llama-server) both go through the library.
        let library = MLXModelLibrary(
            root: directory.deletingLastPathComponent(),
            defaultID: directory.lastPathComponent,
            idleUnload: nil,
            parallel: 1
        )
        let chat: any ChatModel = library
        let loadStart = Date()
        try await library.load()
        defer { Task { await library.stopServers() } }
        FileHandle.standardError.write(
            Data("loaded \(directory.lastPathComponent) in \(Self.seconds(since: loadStart))\n".utf8)
        )

        let request = GenerationRequest(
            messages: [
                ChatMessage(role: .system, content: "You are a helpful agent. Use a tool when one fits."),
                ChatMessage(role: .user, content: prompt),
            ],
            tools: tools ? BuiltinTools.all : [],
            maxTokens: maxTokens
        )
        let start = Date()
        for try await event in chat.generate(request) {
            switch event {
            case .text(let text):
                print(text, terminator: "")
                fflush(stdout)
            case .reasoning(let text):
                FileHandle.standardError.write(Data(text.utf8))
            case .toolCall(let call):
                print("\n[tool call] \(call.name) \(call.argumentsJSON)")
                fflush(stdout)
            case .malformedToolCall(let reason):
                print("\n[unreadable tool call] \(reason)")
                fflush(stdout)
            case .waitingForModel: break
            case .finished(let stats):
                let elapsed = Date().timeIntervalSince(start)
                FileHandle.standardError.write(
                    Data(
                        "\n[done] prompt \(stats.promptTokens) tok, generated \(stats.completionTokens) tok in \(String(format: "%.1f", elapsed))s\n"
                            .utf8
                    )
                )
            }
        }
        await library.stopServers()
    }

    static func seconds(since date: Date) -> String {
        String(format: "%.1fs", Date().timeIntervalSince(date))
    }
}

func resolveModel(_ path: String?) throws -> URL {
    if let path { return URL(fileURLWithPath: path) }
    let root = ProcessInfo.processInfo.environment["MINIONS_MODELS"] ?? "models"
    guard let found = MLXBackend.installedModel(in: URL(fileURLWithPath: root)) else {
        throw ValidationError("No model with a config.json under \(root). Pass --model.")
    }
    return found
}

/// D-140 (experimental): Qwen4 with the Looped-Qwen4 recurrent-depth sidecar vs stock.
struct CheckLoop: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "check-loop",
        abstract: "EXPERIMENTAL: compare Qwen4 with and without a recurrent-depth loop sidecar."
    )

    @Option(help: "Qwen4 (qwen4_moe) model folder.")
    var model: String?

    @Option(help: "The sidecar folder (loop_adapter_mlx.json + .safetensors), e.g. mlx/default_t3.")
    var loop: String

    @Option(help: "Text file to score (next-token NLL); keep it under ~800 tokens.")
    var text: String

    @Option(help: "Prompt for the greedy answer.")
    var prompt = "Write a Swift function that returns the n-th Fibonacci number iteratively. Code only."

    @Option(help: "Tokens to generate per answer.")
    var maxTokens = 200

    func run() async throws {
        let folder = try resolveModel(model)
        let text = try String(contentsOfFile: self.text, encoding: .utf8)
        let rows = try await LoopCheck.run(
            model: folder,
            loop: URL(fileURLWithPath: loop),
            text: text,
            prompt: prompt,
            maxTokens: maxTokens,
            log: { print($0) }
        )
        for row in rows {
            print(
                "\n== T=\(row.passes)  NLL \(String(format: "%.5f", row.nll))  \(String(format: "%.1f", row.tokensPerSecond)) tok/s"
            )
            print(row.answer)
        }
        if rows.count == 2 {
            print(
                String(
                    format: "\nNLL change T=%d vs T=1: %+.5f nats",
                    rows[1].passes,
                    rows[1].nll - rows[0].nll
                )
            )
        }
    }
}

/// rt-006 spike (D-076): an installed MLX model looks at a generated picture through MLXVLM;
/// optionally compares its text-only greedy output with the text-only loader.
struct CheckVision: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "check-vision",
        abstract: "Check that an MLX model sees images (MLXVLM) and keeps its text output."
    )

    @Option(help: "Model folder (default: the first model under $MINIONS_MODELS or ./models).")
    var model: String?

    @Flag(help: "Also load the text-only way and compare greedy text output.")
    var compareText = false

    @Option(help: "Use this image instead of the generated one.")
    var image: String?

    @Option(help: "The question (default: describe shape, colour, number and word).")
    var question = "Describe this image in one sentence: the shape, its colour, the number and the word."

    func run() async throws {
        let folder = try resolveModel(model)
        guard VisionCheck.isVisionCapable(folder) else {
            throw ValidationError("\(folder.lastPathComponent) has no vision tower MLXVLM knows.")
        }
        let image: URL
        if let path = self.image {
            image = URL(fileURLWithPath: path)
        } else {
            image = FileManager.default.temporaryDirectory.appendingPathComponent("minions-vision-check.png")
            try VisionCheck.testImage(number: 47, word: "harbour", to: image)
        }
        print("model: \(folder.lastPathComponent); image: a red circle with 47, the word \"harbour\"")
        let report = try await VisionCheck.run(
            model: folder,
            image: image,
            question: question,
            compareText: compareText
        )
        print(
            String(
                format: "loaded (MLXVLM) in %.1fs; answered in %.1fs",
                report.loadSeconds,
                report.visionSeconds
            )
        )
        print("vision: \(report.visionAnswer)")
        let saw = ["47", "harbour", "red", "circle"].filter { report.visionAnswer.lowercased().contains($0) }
        print("found in the answer: \(saw.joined(separator: ", ")) (\(saw.count)/4)")
        print("text (MLXVLM): \(report.textVLM)")
        if let llm = report.textLLM {
            print("text (MLXLLM): \(llm)")
            print(report.identical == true ? "text output identical" : "text output DIFFERS")
        }
    }
}

/// TRIAL (D-038): upstream BatchTokenIterator vs one at a time, on one text model.
struct CheckBatch: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "check-batch",
        abstract: "TRIAL: compare upstream batched decoding with one at a time on a text model."
    )

    @Option(help: "Model folder.")
    var model: String?

    @Option(help: "Batch sizes, comma-separated.")
    var sizes = "1,2,4,8"

    @Option(help: "Tokens per generation.")
    var tokens = 160

    @Flag(help: "Print both versions of each answer that differs (last round).")
    var showDiffs = false

    @Flag(help: "Load through MLXVLM (our Qwen4VL forward for qwen4_moe).")
    var vlm = false

    @Flag(help: "Use the first prompt in every row (no padding).")
    var same = false

    @Option(help: "A text file put before every prompt (to make long prompts).")
    var context: String?

    @Flag(help: "Ceiling probe: identical rows on copied caches, decode steps only (Inkling 2).")
    var uniform = false

    func run() async throws {
        let folder = try resolveModel(model)
        let sizes = sizes.split(separator: ",").compactMap { Int($0) }
        if uniform {
            let text = try context.map { try String(contentsOfFile: $0, encoding: .utf8) }
            let prompt = (text.map { $0 + "\n\n" } ?? "") + BatchCheck.prompts[0]
            let rates = try await UniformBatchProbe.run(
                model: folder,
                rows: sizes,
                steps: tokens,
                prompt: prompt,
                log: { print($0) }
            )
            for (rows, rate) in rates {
                print(
                    String(
                        format: "| %d rows | %.1f tok/s | %.2fx |",
                        rows,
                        rate,
                        rate / rates[0].tokensPerSecond
                    )
                )
            }
            return
        }
        let text = try context.map { try String(contentsOfFile: $0, encoding: .utf8) }
        let rounds = try await BatchCheck.run(
            model: folder,
            sizes: sizes,
            maxTokens: tokens,
            vlm: vlm,
            context: text,
            same: same,
            log: { print($0) }
        )
        let baseline = rounds[0]
        print("\n| Round | tokens | seconds | tok/s | vs stock | answers = stock |")
        print("|---|---:|---:|---:|---:|---|")
        for round in rounds {
            let same = zip(round.answers, baseline.answers).filter { $0 == $1 }.count
            print(
                String(
                    format: "| %@ | %d | %.1f | %.1f | %.2fx | %d/%d |",
                    round.label,
                    round.tokens,
                    round.seconds,
                    round.tokensPerSecond,
                    round.tokensPerSecond / baseline.tokensPerSecond,
                    same,
                    round.answers.count
                )
            )
        }
        for (i, round) in rounds.enumerated() where i > 0 {
            for (k, pair) in zip(round.answers, baseline.answers).enumerated() where pair.0 != pair.1 {
                let common = zip(pair.0, pair.1).prefix { $0 == $1 }.count
                print("\(round.label) row \(k): differs after \(common) characters")
                if showDiffs && i == rounds.count - 1 {
                    print("--- stock row \(k):\n\(pair.1)\n--- batched row \(k):\n\(pair.0)\n")
                }
            }
        }
    }
}
