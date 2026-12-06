import ArgumentParser
import Foundation
import MinionsCore
import MinionsEngine
import MinionsMLX

/// Proves the single-flight queue and cancellation (RT-001) on the real model, in one process:
/// concurrent asks never overlap, a cancelled generation stops and frees the GPU promptly, and a
/// cancelled waiter leaves the queue without running. Exits non-zero if any check fails.
struct CheckQueue: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "check-queue",
        abstract: "Check the single-flight queue and cancellation on the MLX model."
    )

    @Option(help: "Model folder (default: the first model under $MINIONS_MODELS or ./models).")
    var model: String?

    @Option(help: "Seconds a cancelled generation may take to hand over the GPU.")
    var stopBudget = 1.0

    func run() async throws {
        let directory = try resolveModel(model)
        let chat = MLXChatModel(directory: directory)
        note("loading \(directory.lastPathComponent)")
        try await chat.load()
        _ = await TimedAsk(chat, "Reply with OK.", maxTokens: 16).run()  // warm-up
        var failures: [String] = []
        func check(_ ok: Bool, _ what: String) {
            print("  \(ok ? "ok  " : "FAIL") \(what)")
            if !ok { failures.append(what) }
        }

        print("1. two concurrent asks run one after the other")
        let prompt = "Count from 1 to 40, separated by commas."
        async let a = TimedAsk(chat, prompt, maxTokens: 400).run()
        try await Task.sleep(for: .milliseconds(20))
        async let b = TimedAsk(chat, prompt, maxTokens: 400).run()
        let (ra, rb) = await (a, b)
        print("  A \(ra)\n  B \(rb)")
        check(ra.error == nil && rb.error == nil && ra.events > 0 && rb.events > 0, "both finished")
        check(
            zip2(rb.firstEvent, ra.lastEvent).map { $0 >= $1 } ?? false,
            "B's first token came after A finished (no overlap)"
        )

        print("2. cancelling a running generation frees the GPU for the next")
        let c = Task {
            await TimedAsk(chat, "Write a 2,000-word story about a lighthouse.", maxTokens: 4000).run(
                cancelAfter: 40
            )
        }
        try await Task.sleep(for: .milliseconds(50))
        let d = Task { await TimedAsk(chat, "Reply with OK.", maxTokens: 64).run() }
        let (rc, rd) = await (c.value, d.value)
        print("  C \(rc)\n  D \(rd)")
        check(rc.cancelledAt != nil && rc.events <= 41, "C was cancelled after 40 events")
        let handover = rd.firstEvent.flatMap { first in rc.cancelledAt.map { first - $0 } }
        check(
            handover.map { $0 < .seconds(stopBudget) } ?? false,
            "D started \(handover.map(Self.ms) ?? "-") after the cancel (budget \(stopBudget)s)"
        )
        check(rd.error == nil && rd.events > 0, "D finished normally")

        print("3. cancelling a queued ask removes it without running it")
        let e = Task { await TimedAsk(chat, prompt, maxTokens: 400).run() }
        try await Task.sleep(for: .milliseconds(50))
        let f = Task { await TimedAsk(chat, prompt, maxTokens: 400).run() }
        try await Task.sleep(for: .milliseconds(100))
        let cancelled = ContinuousClock.now
        f.cancel()
        let rf = await f.value
        let left = ContinuousClock.now - cancelled
        let re = await e.value
        print("  E \(re)\n  F \(rf), left the queue in \(Self.ms(left))")
        check(rf.events == 0, "F produced nothing")
        check(left < .milliseconds(100), "F left the queue at once")
        check(re.error == nil && re.events > 0, "E finished normally")

        guard failures.isEmpty else { throw ValidationError("\(failures.count) check(s) failed") }
        print("all checks passed")
    }

    static func ms(_ d: Duration) -> String {
        String(
            format: "%.0f ms",
            Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
        )
    }
}

/// One timed generation. Times are offsets from the program's clock origin, so asks compare.
private struct TimedAsk {
    let chat: MLXChatModel
    let prompt: String
    let maxTokens: Int

    init(_ chat: MLXChatModel, _ prompt: String, maxTokens: Int) {
        self.chat = chat
        self.prompt = prompt
        self.maxTokens = maxTokens
    }

    struct Result: CustomStringConvertible {
        var submitted: ContinuousClock.Instant
        var firstEvent: ContinuousClock.Instant?
        /// The `.finished` event, sent while the ask still holds the model.
        var lastEvent: ContinuousClock.Instant?
        var end: ContinuousClock.Instant
        var events = 0
        var cancelledAt: ContinuousClock.Instant?
        var error: String?

        var description: String {
            let from = { (t: ContinuousClock.Instant?) in t.map { CheckQueue.ms($0 - submitted) } ?? "-" }
            return "first token +\(from(firstEvent)), end +\(from(end)), \(events) events"
                + (cancelledAt.map { _ in ", cancelled +\(from(cancelledAt))" } ?? "")
                + (error.map { ", error: \($0)" } ?? "")
        }
    }

    /// With `cancelAfter`, the ask cancels itself after that many events, as a closed window would.
    func run(cancelAfter: Int? = nil) async -> Result {
        let request = GenerationRequest(
            messages: [ChatMessage(role: .user, content: prompt)],
            maxTokens: maxTokens,
            temperature: 0.6
        )
        var result = Result(submitted: .now, end: .now)
        let consumer = Task { [result] () -> Result in
            var result = result
            do {
                for try await event in chat.generate(request) {
                    result.lastEvent = .now
                    if case .finished = event { continue }
                    if case .waitingForModel = event { continue }
                    result.firstEvent = result.firstEvent ?? .now
                    result.events += 1
                    if let cancelAfter, result.events == cancelAfter {
                        result.cancelledAt = .now
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                }
            } catch is CancellationError {
            } catch {
                result.error = error.localizedDescription
            }
            return result
        }
        result = await withTaskCancellationHandler {
            await consumer.value
        } onCancel: {
            consumer.cancel()
        }
        result.end = .now
        return result
    }
}

private func note(_ text: String) {
    FileHandle.standardError.write(Data("\(text)\n".utf8))
}

private func zip2<A, B>(_ a: A?, _ b: B?) -> (A, B)? {
    guard let a, let b else { return nil }
    return (a, b)
}
