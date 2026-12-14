import ArgumentParser
import Foundation
import MinionsMLX

/// Spike (board prefix-cache): time-to-first-token per agent turn, cold vs from a kept prefix
/// cache (memory and disk). See `PrefixCacheProbe` and docs/dev/performance.md.
struct CheckPrefixCache: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "check-prefix-cache",
        abstract: "Measure how much a kept prompt cache would save per agent turn (spike)."
    )

    @Option(help: "Model folder.")
    var model: String

    @Option(help: "Agent turns to simulate.")
    var turns = 6

    @Option(help: "Bytes of tool output per turn.")
    var toolBytes = 3_000

    @Flag(help: "Compare whole greedy outputs through the real generation path, cache off vs on (D-068).")
    var parity = false

    @Option(help: "Tokens per turn for --parity.")
    var tokens = 64

    @Option(help: "Folder for the cache files (deleted after each turn).")
    var scratch: String = NSTemporaryDirectory() + "minions-prefix-cache"

    @Option(help: "Generations at once on the model (D-038: above 1, text goes through the batch driver).")
    var parallel = 1

    func run() async throws {
        let directory = URL(fileURLWithPath: model, isDirectory: true)
        let chat = MLXChatModel(directory: directory)
        chat.setParallel(parallel)  // D-038: >1 decodes through the batch driver
        print("loading \(directory.lastPathComponent)…")
        try await chat.load()
        let probe = PrefixCacheProbe(turns: turns, toolResultBytes: toolBytes)
        if parity {
            let results = try await probe.parity(model: chat, tokens: tokens, budget: 2 << 30) { print($0) }
            let cold = results.reduce(0) { $0 + $1.coldFirst }
            let cached = results.reduce(0) { $0 + $1.cachedFirst }
            print(
                String(
                    format: "time to first output: cold %.2f s, cached %.2f s (%.1fx)",
                    cold,
                    cached,
                    cold / max(cached, 0.001)
                )
            )
            if results.contains(where: { !$0.same }) { throw ExitCode(1) }
            return
        }
        let results = try await probe.run(model: chat, scratch: URL(fileURLWithPath: scratch)) { print($0) }
        let cold = results.reduce(0) { $0 + $1.cold }
        let warm = results.reduce(0) { $0 + $1.warm }
        let disk = results.reduce(0) { $0 + $1.disk }
        print(
            String(
                format: "total over %d turns: cold %.2f s, warm %.2f s (%.1fx), disk %.2f s (%.1fx)",
                results.count,
                cold,
                warm,
                cold / max(warm, 0.001),
                disk,
                cold / max(disk, 0.001)
            )
        )
        if results.contains(where: { !$0.sameFirstToken }) {
            throw ExitCode(1)
        }
    }
}
