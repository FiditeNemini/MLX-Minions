import ArgumentParser
import Foundation
import MinionsMLX

/// D-081: the cost of long contexts on one model, to choose per-model context limits.
struct CheckContext: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "check-context",
        abstract: "Measure prefill, decode speed, peak memory and recall at several context lengths."
    )

    @Option(help: "Model folder.")
    var model: String

    @Option(help: "Prompt lengths in tokens, comma-separated.")
    var lengths = "32768,65536,131072,262144"

    @Option(help: "D-084: prompt cache for the model in GB (0: none, every prefill cold).")
    var promptCacheGB: Double = 0

    @Flag(help: "D-084: also run the conversation's next turn and report what the cache reused.")
    var followUp = false

    func run() async throws {
        // Each line as it happens: a GPU fault at a long length ends the process (D-081).
        setvbuf(stdout, nil, _IONBF, 0)
        let targets = lengths.split(separator: ",").compactMap {
            Int($0.trimmingCharacters(in: .whitespaces))
        }
        guard !targets.isEmpty, targets.allSatisfy({ $0 >= 1024 }) else {
            throw ValidationError("--lengths takes token counts of at least 1024, e.g. 32768,65536.")
        }
        let directory = URL(fileURLWithPath: model, isDirectory: true)
        // No prompt cache: every prefill is cold.
        let chat = MLXChatModel(directory: directory, promptCacheBytes: Int(promptCacheGB * 1_073_741_824))
        print("loading \(directory.lastPathComponent)…")
        try await chat.load()
        print("target | prompt tokens | prefill s | prefill tok/s | decode tok/s | peak GB | recall | answer")
        for target in targets {
            print("running \(target)…")
            let r = try await ContextProbe().run(model: chat, tokens: target, followUp: followUp)
            print(
                String(
                    format: "%d | %d | %.1f | %.0f | %.1f | %.1f | %@ | %@",
                    r.target,
                    r.promptTokens,
                    r.prefillSeconds,
                    r.prefillRate,
                    r.decodeRate,
                    Double(r.peakBytes) / 1e9,
                    r.recalled ? "yes" : "NO",
                    r.answer.replacingOccurrences(of: "\n", with: " ")
                )
            )
            if let seconds = r.followUpPrefillSeconds, let reused = r.followUpReusedTokens {
                print(
                    String(
                        format: "first turn %.1f s; next turn %.1f s, %d tokens reused from the cache",
                        r.wallSeconds,
                        seconds,
                        reused
                    )
                )
            }
        }
    }
}
