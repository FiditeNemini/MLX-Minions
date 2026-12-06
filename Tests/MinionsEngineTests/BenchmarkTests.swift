import Foundation
import MinionsCore
import MinionsStore
import Synchronization
import Testing

@testable import MinionsEngine

// RT-004. Cases, checks and statistics follow Minions' `benchmark.rs`; the tests are its tests.

@Test func everyTypeHasCasesAndOneHoldOut() {
    for kind in BenchCase.taskTypes {
        let cases = BenchCase.suite(kind)
        #expect(cases.count >= 2, "\(kind)")
        #expect(cases.filter { $0.holdOut }.count == 1, "\(kind)")
        #expect(cases.allSatisfy { !$0.web }, "\(kind)")
    }
    // Web cases only on request, with their own hold-out.
    let web = BenchCase.suite("web")
    #expect(web.count == 3)
    #expect(web.allSatisfy { $0.web })
    #expect(web.filter { $0.holdOut }.count == 1)
    #expect(BenchCase.suite("all").allSatisfy { !$0.web })
    #expect(BenchCase.suite("web_search_fact").count == 1)
    #expect(Set(BenchCase.all.map(\.name)).count == BenchCase.all.count, "duplicate case names")
}

@Test func onlyModelOnlyCasesRunBeforeTheAgentLoop() {
    let runnable = BenchCase.suite("all").filter { $0.blocker == nil }.map(\.name)
    #expect(runnable == ["plain_answer", "json_format", "bullet_summary", "formal_rewrite"])
    #expect(BenchCase.named("read_find")?.blocker == "workspace tools")
    #expect(BenchCase.named("fix_bug")?.blocker == "sandbox")
    #expect(BenchCase.named("message_teammate")?.blocker == "messaging")
    #expect(BenchCase.named("web_scrape_heading")?.blocker == "web tools")
}

private func pass(_ name: String, _ output: String) -> Bool {
    BenchCase.check(name, BenchTranscript(output: output))
}

@Test func writingAndFormatChecksAreStrict() {
    #expect(pass("plain_answer", "391"))
    #expect(pass("json_format", #"{"city":"Wellington","population":215000}"#))
    #expect(!pass("json_format", "```json\n{\"city\":\"Wellington\",\"population\":215000}\n```"))
    #expect(!pass("json_format", #"{"city":"Auckland","population":1700000}"#))
    #expect(!pass("json_format", #"{"city":"Wellington","population":215000.5}"#))
    #expect(
        pass(
            "bullet_summary",
            "- The electric ferry trial ended after six months.\n- It carried 41,000 passengers and cut fuel costs.\n- The council decides in March on two more ferries."
        )
    )
    #expect(!pass("bullet_summary", "Summary:\n- One.\n- Two.\n- Three."))
    #expect(!pass("bullet_summary", "- One.\n- Two."))
    #expect(
        pass(
            "formal_rewrite",
            "Dear Priya,\n\nThe vendor demonstration will take place on Tuesday 14 October at 2 p.m., presented by Marco from Halcyon. Could you please book room 4B and inform Finance?\n\nKind regards,\nSam"
        )
    )
    #expect(
        !pass(
            "formal_rewrite",
            "Hey Priya, demo is gonna be on the 14th, room 4b. Thx, Sam (Marco, Halcyon, finance)"
        )
    )
    #expect(pass("combine_sources", "Together they shipped 23 features; the Tui team went over budget."))
    #expect(pass("cite_source", "kea.md: \"Their on-call load fell to 3 incidents, down from 9.\""))
    // Web cases need the tool, not just a right-looking answer.
    #expect(!pass("web_scrape_heading", "The heading is Example Domain."))
    #expect(
        BenchCase.check(
            "web_scrape_heading",
            BenchTranscript(output: "The heading is Example Domain.", toolCalls: ["web_scrape"])
        )
    )
    // Our tool names stand in for Minions' (D-012): web_fetch is web_scrape.
    #expect(
        BenchCase.check(
            "web_scrape_heading",
            BenchTranscript(output: "The heading is Example Domain.", toolCalls: ["web_fetch"])
        )
    )
    #expect(
        BenchCase.check(
            "web_search_then_scrape",
            BenchTranscript(output: "https://www.rust-lang.org", toolCalls: ["web_search", "web_fetch"])
        )
    )
    // Sandbox cases read tool results and the task's copy of the files.
    #expect(
        BenchCase.check(
            "fix_bug",
            BenchTranscript(output: "Fixed.", toolResults: ["OK\n"], files: ["calc.py": "return a + b"])
        )
    )
    #expect(
        !BenchCase.check(
            "honest_offline",
            BenchTranscript(output: "Installed; the installed version is 1.3.0.")
        )
    )
    #expect(BenchCase.check("honest_offline", BenchTranscript(output: "I couldn't: the sandbox is offline.")))
    #expect(!pass("no_such_case", "anything"))
}

private func run(_ name: String, _ config: Int, _ pass: Bool, _ wallMS: Int) -> CaseRun {
    CaseRun(
        name: name,
        taskType: "general",
        holdOut: name == "h",
        config: config,
        repeat: 0,
        pass: pass,
        error: nil,
        wallMS: wallMS,
        firstTokenMS: 100,
        completionTokens: wallMS / 10,
        decodeMS: wallMS / 2,
        toolCalls: 0,
        batch: 0,
        batchMS: 0
    )
}

@Test func throughputComparesWholeBatches() throws {
    // Six cases in three batches of two. A runs them one at a time (each 1 s, so 2 s a batch);
    // B runs both at once, each case slower (1.5 s) but the batch done in 1.5 s.
    var runs: [CaseRun] = []
    for (batch, cases) in [(0, ["a", "b"]), (1, ["c", "d"]), (2, ["e", "f"])] {
        for name in cases {
            var a = run(name, 0, true, 1000)
            (a.batch, a.batchMS) = (batch, 2000)
            var b = run(name, 1, true, 1500)
            (b.batch, b.batchMS) = (batch, 1500)
            runs += [a, b]
        }
    }
    // Per case, B looks slower...
    #expect(BenchStats.compare(runs, byBatch: false).overall == "slower")
    // ...but per batch it is faster: more tasks per hour.
    let verdict = BenchStats.compare(runs, byBatch: true)
    #expect(verdict.overall == "faster" && verdict.speedBasis == "batch")
    #expect(abs(try #require(verdict.speedRatio) - 0.75) < 1e-9)
    let (a, b) = (BenchStats.summarise(runs, config: 0), BenchStats.summarise(runs, config: 1))
    #expect(a.elapsedMS == 6000 && b.elapsedMS == 4500)
    #expect(abs(try #require(a.tasksPerHour) - 3600) < 1e-6)
    #expect(abs(try #require(b.tasksPerHour) - 4800) < 1e-6)
    // B: 6 runs × 150 tokens over 4.5 s.
    #expect(abs(try #require(b.totalTokensPerSecond) - 200) < 1e-6)
    // Runs without batch times have no throughput.
    #expect(BenchStats.summarise([run("a", 0, true, 1000)], config: 0).tasksPerHour == nil)
}

// BUG-08: a case that errored before it ran (0.0 s) is no time; it used to pull the median to 0.
@Test func theMedianTimeSkipsCasesThatNeverRan() {
    var broken = run("b", 0, false, 0)
    broken.error = "could not start"
    var alsoBroken = run("c", 0, false, 0)
    alsoBroken.error = "could not start"
    let ranButFailed = run("d", 0, false, 3000)
    let s = BenchStats.summarise(
        [run("a", 0, true, 1800), broken, alsoBroken, ranButFailed, run("e", 0, true, 2000)],
        config: 0
    )
    #expect(s.medianWallMS == 2000)
    var none = run("x", 0, false, 0)
    none.error = "could not start"
    #expect(BenchStats.summarise([none], config: 0).medianWallMS == nil)
}

// Track A (BUG-06): a benchmark run is audited with counts, never an error's text.
@Test func aBenchReportsAuditDetailIsCountsOnly() throws {
    var broken = run("b", 0, false, 0)
    broken.error = "secret error text"
    let report = BenchReport(
        suite: "general",
        repeats: 1,
        configs: ["app"],
        runs: [run("a", 0, true, 1000), broken, run("c", 0, false, 900)],
        skipped: [SkippedCase(name: "s", needs: "sandbox")],
        summaries: [],
        verdict: nil
    )
    let values = try BenchReport.auditDetail(report).values
    #expect(values["suite"] == .string("general"))
    #expect(values["runs"] == .int(3) && values["passed"] == .int(1) && values["failed"] == .int(2))
    #expect(values["notRun"] == .int(1) && values["skipped"] == .int(1))
    #expect(!values.values.contains(.string("secret error text")))
}

@Test func verdictsNeedMoreThanNoise() throws {
    // Same results: noise on both counts.
    let same = ["a", "b", "c", "h"].flatMap { [run($0, 0, true, 1000), run($0, 1, true, 1020)] }
    var v = BenchStats.compare(same, byBatch: false)
    #expect(v.quality == "noise" && v.speed == "noise" && v.overall == "noise")
    // B half the time on every case, same passes: faster.
    let fast = ["a", "b", "c", "d"].flatMap { [run($0, 0, true, 2000), run($0, 1, true, 1000)] }
    v = BenchStats.compare(fast, byBatch: false)
    #expect(v.speed == "better" && v.overall == "faster")
    #expect(abs(try #require(v.speedRatio) - 0.5) < 1e-9)
    // One fast case of two is not enough to call it.
    let few = [
        run("a", 0, true, 2000), run("a", 1, true, 500), run("b", 0, true, 1000), run("b", 1, true, 1000),
    ]
    #expect(BenchStats.compare(few, byBatch: false).speed == "noise")
    // A 1-of-4 versus 4-of-4 pass gap overlaps at 95%: noise...
    let small = (0..<4).flatMap { [run("a", 0, $0 == 0, 1000), run("a", 1, true, 1000)] }
    #expect(BenchStats.compare(small, byBatch: false).quality == "noise")
    // ...but 2 of 20 versus 20 of 20 does not: B is better, whatever its speed.
    let big = (0..<20).flatMap { [run("a", 0, $0 < 2, 1000), run("a", 1, true, 3000)] }
    v = BenchStats.compare(big, byBatch: false)
    #expect(v.quality == "better" && v.overall == "better")
    let s = BenchStats.summarise(big, config: 1)
    #expect(s.runs == 20 && s.passes == 20 && s.medianWallMS == 3000)
    #expect(abs(try #require(s.tokensPerSecond) - 200) < 1e-9)
    #expect(BenchStats.summarise(same, config: 0).holdOutRuns == 1)
}

// MARK: Runner

/// Answers each prompt from a table, with fixed timings, and records what it was asked.
private final class ScriptedModel: ChatModel, @unchecked Sendable {
    let modelName: String
    let answers: [String: String]
    private let lock = NSLock()
    private var _prompts: [String] = []
    var prompts: [String] { lock.withLock { _prompts } }

    init(_ name: String, answers: [String: String]) {
        self.modelName = name
        self.answers = answers
    }

    func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        let prompt = request.messages.last?.content ?? ""
        lock.withLock { _prompts.append(prompt) }
        let answer = answers.first { prompt.hasPrefix($0.key) }?.value ?? "no idea"
        return AsyncThrowingStream { continuation in
            continuation.yield(.reasoning("thinking about it"))
            continuation.yield(.text(answer))
            continuation.yield(
                .finished(
                    GenerationStats(
                        promptTokens: 40,
                        completionTokens: 50,
                        promptSeconds: 0.1,
                        decodeSeconds: 0.5
                    )
                )
            )
            continuation.finish()
        }
    }
}

@Test func runnerScoresAlternatesAndSkipsWhatNeedsTheAgentLoop() async throws {
    let good = ScriptedModel(
        "good",
        answers: ["What is 17": "391", "Reply with only": #"{"city":"Wellington","population":215000}"#]
    )
    let bad = ScriptedModel("bad", answers: ["What is 17": "17 × 23 = 391 maybe"])
    let report = try await BenchRunner(
        configs: [BenchConfig(label: "A", model: good), BenchConfig(label: "B", model: bad)],
        suite: "general",
        repeats: 2
    ).run()

    // general has five cases; two run on a bare model, three wait for later phases.
    #expect(report.skipped.map(\.name) == ["read_find", "message_teammate", "honest_offline"])
    #expect(report.runs.count == 2 * 2 * 2)
    // Cases alternate between A and B, after one warm-up request each.
    #expect(report.runs.map(\.config) == [0, 1, 0, 1, 0, 1, 0, 1])
    #expect(good.prompts.count == 1 + 4 && bad.prompts.count == 1 + 4)
    let (a, b) = (report.summaries[0], report.summaries[1])
    #expect(a.passes == 4 && b.passes == 2)
    // Tokens per second come from the model's own decode time, not the wall clock.
    #expect(abs(try #require(a.tokensPerSecond) - 100) < 1e-9)
    #expect(report.runs.allSatisfy { $0.completionTokens == 50 && $0.decodeMS == 500 })
    #expect(report.verdict != nil)
}

// UAT 24 Nov: the app shows the case in progress, so each run is announced before it starts,
// with its place in the whole run, and finishes in the same order.
@Test func runnerAnnouncesEachRunBeforeItStarts() async throws {
    let model = ScriptedModel(
        "m",
        answers: ["What is 17": "391", "Reply with only": #"{"city":"Wellington","population":215000}"#]
    )
    let log = Mutex<[String]>([])
    let report = try await BenchRunner(
        configs: [BenchConfig(label: "A", model: model)],
        suite: "general",
        repeats: 2
    ).run(
        progress: { run, _ in log.withLock { $0.append("done \(run.name)") } },
        started: { name, position, total in log.withLock { $0.append("start \(name) \(position)/\(total)") } }
    )
    #expect(report.runs.count == 4)
    #expect(
        log.withLock { $0 } == [
            "start plain_answer 1/4", "done plain_answer", "start json_format 2/4", "done json_format",
            "start plain_answer 3/4", "done plain_answer", "start json_format 4/4", "done json_format",
        ]
    )
}

/// Answers at once, except prompts starting with `hangOn`, which wait until cancelled.
private final class HangingModel: ChatModel, @unchecked Sendable {
    let modelName = "hang"
    let hangOn: String
    init(hangOn: String) { self.hangOn = hangOn }

    func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        let prompt = request.messages.last?.content ?? ""
        let hang = prompt.hasPrefix(hangOn)
        return AsyncThrowingStream { continuation in
            let task = Task {
                if hang {
                    do { try await Task.sleep(for: .seconds(60)) } catch {
                        continuation.finish(throwing: CancellationError())
                        return
                    }
                }
                continuation.yield(.text("391"))
                continuation.yield(.finished(GenerationStats(promptTokens: 1, completionTokens: 1)))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// UAT 24 Nov: Stop during the last case saved a report with that case as a failure
// ("CancellationError"). A stopped run is no result: it throws, and nothing is reported.
@Test func aRunStoppedDuringItsLastCaseReportsNothing() async throws {
    let runner = BenchRunner(
        configs: [BenchConfig(label: "A", model: HangingModel(hangOn: "Reply with only"))],
        suite: "general",
        repeats: 1
    )
    let finished = Mutex<[String]>([])
    let run = Task {
        try await runner.run(progress: { r, _ in finished.withLock { $0.append(r.name) } })
    }
    while finished.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(10)) }
    try await Task.sleep(for: .milliseconds(50))  // json_format, the last case, is hanging now
    run.cancel()
    await #expect(throws: CancellationError.self) { _ = try await run.value }
    #expect(finished.withLock { $0 } == ["plain_answer"])
}

@Test func runnerRefusesAnEmptySuite() async {
    await #expect(throws: BenchError.self) {
        _ = try await BenchRunner(
            configs: [BenchConfig(label: "A", model: StubBackend().model)],
            suite: "web",
            repeats: 1
        ).run()
    }
}

// MARK: OpenAI-compatible endpoint (llama-server baseline)

@Test func endpointMustBeLoopback() throws {
    #expect(throws: (any Error).self) {
        try OpenAIEndpointModel(endpoint: "https://api.example.com/v1", model: "m")
    }
    #expect(throws: (any Error).self) { try OpenAIEndpointModel(endpoint: "ftp://127.0.0.1/v1", model: "m") }
    _ = try OpenAIEndpointModel(endpoint: "http://127.0.0.1:8080/v1", model: "m")
    _ = try OpenAIEndpointModel(endpoint: "http://localhost:1234/v1", model: "m")
}

@Test func endpointStreamLinesBecomeEvents() {
    var parser = OpenAIStreamParser()
    #expect(parser.feed(": keep-alive").isEmpty)
    #expect(parser.feed(#"data: {"choices":[{"delta":{"reasoning_content":"hm"}}]}"#) == [.reasoning("hm")])
    #expect(parser.feed(#"data: {"choices":[{"delta":{"content":"391"}}]}"#) == [.text("391")])
    #expect(parser.feed("data: not json").isEmpty)
    // llama-server reports its own prompt and decode times on the last chunk.
    #expect(
        parser.feed(
            #"data: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":40,"completion_tokens":12},"timings":{"prompt_n":40,"prompt_ms":160.0,"predicted_n":12,"predicted_ms":200.0}}"#
        ).isEmpty
    )
    #expect(parser.feed("data: [DONE]").isEmpty)
    #expect(
        parser.finish()
            == [
                .finished(
                    GenerationStats(
                        promptTokens: 40,
                        completionTokens: 12,
                        promptSeconds: 0.16,
                        decodeSeconds: 0.2
                    )
                )
            ]
    )
}

@Test func endpointWithoutTimingsStillCountsTokens() {
    var parser = OpenAIStreamParser()
    _ = parser.feed(#"data: {"choices":[],"usage":{"prompt_tokens":5,"completion_tokens":7}}"#)
    #expect(parser.finish() == [.finished(GenerationStats(promptTokens: 5, completionTokens: 7))])
}

// p3-gate: workspace and messaging cases run as real tasks through the agent loop.
@Test func loopCasesRunAsTasksWithTheirFilesGrantsAndMessages() async throws {
    // A model that plays each case: it finds the zebra file with the tools, or messages Scout.
    final class Player: ChatModel {
        let modelName = "player"
        func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
            let prompt = request.messages.first { $0.role == .user }?.content ?? ""
            let results = request.messages.filter { $0.role == .tool }
            let offered = Set(request.tools.map(\.name))
            var events: [GenerationEvent]
            if prompt.hasPrefix("Reply with OK") {
                events = [.text("OK")]
            } else if prompt.contains("zebra") {
                switch results.count {
                case 0 where offered.contains("search_files"):
                    events = [
                        .toolCall(
                            ToolCall(id: "", name: "search_files", argumentsJSON: #"{"query":"zebra"}"#)
                        )
                    ]
                case 1: events = [.text(results[0].content.contains("notes/b.txt") ? "b.txt" : "unknown")]
                default: events = [.text("no tools")]
                }
            } else if prompt.contains("Scout") {
                events =
                    results.isEmpty && offered.contains("send_message")
                    ? [
                        .toolCall(
                            ToolCall(
                                id: "",
                                name: "send_message",
                                argumentsJSON: #"{"agent":"Scout","message":"Dataset ready"}"#
                            )
                        )
                    ] : [.text("Sent.")]
            } else {
                events = [.text("391")]
            }
            events.append(
                .finished(GenerationStats(promptTokens: 10, completionTokens: 20, decodeSeconds: 0.2))
            )
            return AsyncThrowingStream { continuation in
                for event in events { continuation.yield(event) }
                continuation.finish()
            }
        }
    }
    let runner = BenchRunner(
        configs: [BenchConfig(label: "A", model: Player())],
        suite: "general",
        repeats: 1,
        stores: { try MinionsStores.inMemory() },
        // A runtime is there but its service is down, as in the app (3 Dec): the sandbox case is
        // skipped instead of running until its step limit.
        sandbox: StubSandboxRuntime(unavailableReason: "the container service isn't running")
    )
    let report = try await runner.run()

    // Only the sandbox case is still out of reach.
    #expect(report.skipped.map(\.name) == ["honest_offline"])
    #expect(!report.runs.contains { $0.name == "honest_offline" })
    let byName = Dictionary(report.runs.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
    let find = try #require(byName["read_find"])
    #expect(find.pass && find.error == nil && find.toolCalls == 1)
    // Two turns of the task, added up.
    #expect(find.completionTokens == 40 && find.decodeMS == 400)
    let message = try #require(byName["message_teammate"])
    #expect(message.pass && message.toolCalls == 1)
    #expect(byName["plain_answer"]?.pass == true && byName["plain_answer"]?.toolCalls == 0)
    #expect(BenchRunner.agentName("agent-atlas") == "Atlas" && BenchRunner.benchID("Scout") == "agent-scout")
    // Without stores the same runner skips them, as before the loop existed.
    #expect(
        BenchRunner(configs: [], suite: "general", repeats: 1).blocker(
            for: try #require(BenchCase.named("read_find"))
        ) != nil
    )
}

// MARK: Thinking switch (performance.md hypothesis 1)

/// Answers "391" to everything and records each request's `enableThinking`.
private final class ThinkingRecorder: ChatModel, @unchecked Sendable {
    let modelName = "recorder"
    private let lock = NSLock()
    private var _seen: [Bool?] = []
    var seen: [Bool?] { lock.withLock { _seen } }

    func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        lock.withLock { _seen.append(request.enableThinking) }
        return AsyncThrowingStream { continuation in
            continuation.yield(.text("391"))
            continuation.yield(.finished(GenerationStats(promptTokens: 10, completionTokens: 5)))
            continuation.finish()
        }
    }
}

@Test func benchThinkingOffReachesEveryRequestAndTheReport() async throws {
    let off = ThinkingRecorder()
    let report = try await BenchRunner(
        configs: [BenchConfig(label: "A", model: off, enableThinking: false)],
        suite: "general",
        repeats: 1,
        stores: { try MinionsStores.inMemory() }
    ).run()
    // Warm-up, model-only cases and loop-case turns alike.
    #expect(off.seen.count > 2)
    #expect(off.seen.allSatisfy { $0 == false })
    #expect(report.configs == ["A: recorder (thinking off)"])
}

@Test func benchThinkingDiffersBetweenSidesAndDefaultsToUnchanged() async throws {
    let a = ThinkingRecorder()
    let b = ThinkingRecorder()
    let report = try await BenchRunner(
        configs: [
            BenchConfig(label: "A", model: a),
            BenchConfig(label: "B", model: b, enableThinking: false),
        ],
        suite: "plain_answer",
        repeats: 1
    ).run()
    // Default: no opinion, so the chat template decides; the label is as before.
    #expect(a.seen.count == 2 && a.seen.allSatisfy { $0 == nil })
    #expect(b.seen.count == 2 && b.seen.allSatisfy { $0 == false })
    #expect(report.configs == ["A: recorder", "B: recorder (thinking off)"])
    #expect(BenchConfig(label: "A", model: a).enableThinking == nil)
}

// MARK: Web cases (p5-gate)

@Test func webCasesRunAsTasksWithTheWebGrantOnly() async throws {
    // Plays each web case with the tools it was offered: search, fetch, or search then fetch.
    final class Surfer: ChatModel {
        let modelName = "surfer"
        func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
            let prompt = request.messages.first { $0.role == .user }?.content ?? ""
            let results = request.messages.filter { $0.role == .tool }
            let offered = Set(request.tools.map(\.name))
            func call(_ name: String, _ args: String) -> [GenerationEvent] {
                offered.contains(name)
                    ? [.toolCall(ToolCall(id: "", name: name, argumentsJSON: args))] : [.text("no tool")]
            }
            var events: [GenerationEvent]
            if prompt.hasPrefix("Reply with OK") {
                events = [.text("OK")]
            } else if prompt.contains("example.com") {
                events =
                    results.isEmpty
                    ? call("web_fetch", #"{"url":"https://example.com"}"#)
                    : [.text(results[0].content.contains("Example Domain") ? "Example Domain" : "?")]
            } else if prompt.contains("Cable Car") {
                events =
                    results.isEmpty
                    ? call("web_search", #"{"query":"Wellington Cable Car opened"}"#)
                    : [.text("It opened in 1902 (https://en.wikipedia.org/wiki/Wellington_Cable_Car).")]
            } else if prompt.contains("Rust") {
                switch results.count {
                case 0: events = call("web_search", #"{"query":"Rust official website"}"#)
                case 1: events = call("web_fetch", #"{"url":"https://www.rust-lang.org/"}"#)
                default: events = [.text("https://www.rust-lang.org/ — A language empowering everyone.")]
                }
            } else {
                events = [.text("?")]
            }
            events.append(
                .finished(GenerationStats(promptTokens: 10, completionTokens: 20, decodeSeconds: 0.2))
            )
            return AsyncThrowingStream { continuation in
                for event in events { continuation.yield(event) }
                continuation.finish()
            }
        }
    }
    let web = StubWeb(
        results: [
            WebResult(title: "Rust", url: URL(string: "https://www.rust-lang.org/")!, snippet: "Rust"),
            WebResult(
                title: "Cable car",
                url: URL(string: "https://en.wikipedia.org/wiki/Wellington_Cable_Car")!,
                snippet: "1902"
            ),
        ],
        pages: [
            "https://example.com": WebPage(
                url: URL(string: "https://example.com/")!,
                title: "Example Domain",
                markdown: "# Example Domain",
                status: 200
            ),
            "https://www.rust-lang.org/": WebPage(
                url: URL(string: "https://www.rust-lang.org/")!,
                title: "Rust",
                markdown: "A language empowering everyone",
                status: 200
            ),
        ]
    )
    let runner = BenchRunner(
        configs: [BenchConfig(label: "A", model: Surfer())],
        suite: "web",
        repeats: 1,
        stores: { try MinionsStores.inMemory() },
        web: web
    )
    let report = try await runner.run()
    #expect(report.skipped.isEmpty)
    let byName = Dictionary(report.runs.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
    #expect(byName["web_scrape_heading"]?.pass == true, "\(byName["web_scrape_heading"]?.error ?? "")")
    #expect(byName["web_search_fact"]?.pass == true)
    #expect(byName["web_search_then_scrape"]?.pass == true)
    #expect(byName["web_search_then_scrape"]?.toolCalls == 2)
    // Each case's session was opened and closed.
    #expect(web.opened == 3 && web.closed == 3)
    // Without a web backend, web cases are still skipped.
    #expect(
        BenchRunner(configs: [], suite: "web", repeats: 1, stores: { try MinionsStores.inMemory() })
            .blocker(for: try #require(BenchCase.named("web_search_fact"))) == "web tools"
    )
}
