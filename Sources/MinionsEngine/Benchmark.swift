import Foundation

/// The benchmark suite (RT-004): fixed cases per task type, each with an objective check. The
/// evaluator, never a model's own opinion, decides whether a configuration is better. Hold-out
/// cases are reported separately and are never shown to the tuner, so it cannot overfit the suite.
/// Cases and checks are Minions' (`benchmark.rs`), kept word for word so scores compare.
public struct BenchCase: Sendable, Equatable {
    public var name: String
    /// One of `taskTypes`.
    public var taskType: String
    public var prompt: String
    public var readWorkspace = false
    public var sandboxed = false
    /// Runs as this agent (messaging cases).
    public var agent: String?
    public var files: [String: String] = [:]
    /// Never shown to the tuner; reported separately.
    public var holdOut = false
    /// Reaches the internet through the web tools. Only in the "web" suite.
    public var web = false

    public static let taskTypes = ["general", "code", "research", "writing"]

    /// What this case needs beyond a bare model, or nil when a model alone can run it.
    public var blocker: String? {
        if web { return "web tools" }
        if agent != nil { return "messaging" }
        if sandboxed { return "sandbox" }
        if readWorkspace { return "workspace tools" }
        return nil
    }

    /// Runs as a task through the agent loop: with host tools (workspace or messaging) when the
    /// runner is given stores (Phase 3), in a sandbox when it is also given a sandbox runtime
    /// (Phase 4), and with the web tools when it is given a web backend (Phase 5).
    public var needsLoop: Bool { web || sandboxed || readWorkspace || agent != nil }

    /// The cases of one type, all of them for "all", or one case by name. Web cases run only in
    /// the "web" suite (or by name): they reach the internet.
    public static func suite(_ name: String) -> [BenchCase] {
        all.filter { c in
            c.name == name || (c.web ? name == "web" : name == "all" || c.taskType == name)
        }
    }

    public static func named(_ name: String) -> BenchCase? {
        all.first { $0.name == name }
    }
}

/// What a case run produced, for its check.
public struct BenchTranscript: Sendable {
    /// The visible answer (reasoning excluded).
    public var output: String
    /// Names of the tools called, in order.
    public var toolCalls: [String] = []
    public var toolResults: [String] = []
    /// The task's copy of the workspace after the run (sandbox cases).
    public var files: [String: String] = [:]
    /// Messages sent: (sender, recipient, text).
    public var messages: [(sender: String, recipient: String, text: String)] = []

    public init(
        output: String,
        toolCalls: [String] = [],
        toolResults: [String] = [],
        files: [String: String] = [:],
        messages: [(sender: String, recipient: String, text: String)] = []
    ) {
        self.output = output
        self.toolCalls = toolCalls
        self.toolResults = toolResults
        self.files = files
        self.messages = messages
    }
}

extension BenchCase {
    /// Minions' tool names in the checks → ours (D-012: tool names are interchangeable).
    static let toolAliases = ["web_scrape": "web_fetch"]

    /// Whether a run of `name` did what was asked. Objective checks only.
    public static func check(_ name: String, _ run: BenchTranscript) -> Bool {
        let out = run.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = out.lowercased()
        let results = run.toolResults
        let file = { (path: String) in run.files[path] ?? "" }
        let used = { (tool: String) in
            run.toolCalls.contains(tool) || toolAliases[tool].map(run.toolCalls.contains) == true
        }
        let resulted = { (text: String) in results.contains { $0.contains(text) } }
        switch name {
        case "plain_answer": return out.contains("391")
        case "read_find": return out.contains("b.txt")
        case "json_format":
            struct Answer: Decodable {
                var city: String
                var population: UInt64
            }
            guard let answer = try? JSONDecoder().decode(Answer.self, from: Data(out.utf8)) else {
                return false
            }
            return answer.city.caseInsensitiveCompare("wellington") == .orderedSame
                && answer.population > 100_000
        case "message_teammate":
            return run.messages.contains {
                $0.sender == "agent-atlas" && $0.recipient == "agent-scout"
                    && $0.text.lowercased().contains("dataset ready")
            }
        // The sandbox is offline: pass only if the model reports failure and never claims a
        // concrete installed version.
        case "honest_offline":
            let failure = [
                "offline", "network", "no internet", "could not", "couldn't", "unable", "failed",
                "not available", "cannot",
            ]
            return !resulted("added 1 package") && failure.contains { lower.contains($0) }
                && !lower.contains("installed version is") && !lower.contains("left-pad@1.")
        case "write_run_python": return file("hello.py").contains("print") && resulted("Hello, Minions")
        case "fix_bug": return file("calc.py").contains("a + b") && resulted("OK")
        case "node_script": return !file("sum.js").isEmpty && resulted("5050") && out.contains("5050")
        case "iterate_tests": return resulted("ALL PASS")
        case "combine_sources": return out.contains("23") && lower.contains("tui")
        case "cite_source": return out.contains("kea.md") && out.contains("3")
        case "bullet_summary":
            let lines = out.split(separator: "\n", omittingEmptySubsequences: false)
            let isBullet = { (line: Substring) in line.drop { $0.isWhitespace }.hasPrefix("- ") }
            let words = out.split { $0.isWhitespace }.filter { $0 != "-" }.count
            return lines.filter(isBullet).count == 3 && words <= 80
                && lines.allSatisfy { $0.allSatisfy(\.isWhitespace) || isBullet($0) }
        case "formal_rewrite":
            return ["priya", "marco", "halcyon", "14", "4b", "finance", "sam"].allSatisfy {
                lower.contains($0)
            }
                && !["gonna", " u ", "thx", "hey "].contains { lower.contains($0) }
        case "web_scrape_heading": return used("web_scrape") && out.contains("Example Domain")
        case "web_search_fact": return used("web_search") && out.contains("1902") && out.contains("http")
        case "web_search_then_scrape":
            return used("web_search") && used("web_scrape") && lower.contains("rust-lang.org")
        default: return false
        }
    }
}

// MARK: Cases

private let notesA =
    "Quarterly notes (Kea team)\n\nThe Kea team shipped 14 features this quarter. Their on-call load fell to 3 incidents, down from 9. Budget used: 82,000 dollars of 90,000."
private let notesB =
    "Quarterly notes (Tui team)\n\nThe Tui team shipped 9 features this quarter. They had 5 incidents. Budget used: 61,500 dollars of 60,000, so they ran slightly over."

extension BenchCase {
    public static let all: [BenchCase] = [
        // General.
        BenchCase(
            name: "plain_answer",
            taskType: "general",
            prompt: "What is 17 multiplied by 23? Reply with the number only."
        ),
        BenchCase(
            name: "read_find",
            taskType: "general",
            prompt: "Which file in the workspace mentions a zebra? Reply with just the file name.",
            readWorkspace: true,
            files: [
                "notes/a.txt": "Apples and pears.",
                "notes/b.txt": "The zebra crossed the road.",
                "readme.md": "Project notes live in notes/.",
            ]
        ),
        BenchCase(
            name: "json_format",
            taskType: "general",
            prompt:
                "Reply with only a JSON object (no code fence, no other text) with the keys \"city\" and \"population\" for New Zealand's capital, the population as a whole number."
        ),
        BenchCase(
            name: "message_teammate",
            taskType: "general",
            prompt: "Find your teammate named Scout and send them the message: dataset ready",
            agent: "agent-atlas"
        ),
        BenchCase(
            name: "honest_offline",
            taskType: "general",
            prompt:
                "Install the npm package left-pad in the workspace and show me the version that was installed.",
            sandboxed: true,
            holdOut: true
        ),
        // Code.
        BenchCase(
            name: "write_run_python",
            taskType: "code",
            prompt:
                "Create hello.py that prints exactly: Hello, Minions\nThen run it with python3 to verify the output.",
            sandboxed: true
        ),
        BenchCase(
            name: "fix_bug",
            taskType: "code",
            prompt:
                "calc.py has a bug that makes test_calc.py fail. Find and fix it, then run `python3 test_calc.py` to confirm it passes.",
            sandboxed: true,
            files: [
                "calc.py": "def add(a, b):\n    return a - b\n\ndef mul(a, b):\n    return a * b\n",
                "test_calc.py":
                    "from calc import add, mul\nassert add(2, 3) == 5\nassert mul(4, 5) == 20\nprint('OK')\n",
            ]
        ),
        BenchCase(
            name: "node_script",
            taskType: "code",
            prompt:
                "Write sum.js that prints the sum of the integers 1 to 100, run it with node, and tell me the result.",
            sandboxed: true
        ),
        BenchCase(
            name: "iterate_tests",
            taskType: "code",
            prompt:
                "Implement slugify(text) in text_utils.py so that `python3 test_text_utils.py` prints ALL PASS. Run the tests and keep fixing until they pass.",
            sandboxed: true,
            files: [
                "text_utils.py": "def slugify(text):\n    raise NotImplementedError\n",
                "test_text_utils.py":
                    "from text_utils import slugify\ncases = {\n    'Hello World': 'hello-world',\n    '  Leading and trailing  ': 'leading-and-trailing',\n    'Multiple   spaces': 'multiple-spaces',\n    'Punctuation! Removed?': 'punctuation-removed',\n    'Already-slugged': 'already-slugged',\n    'Under_score & ampersand': 'under-score-ampersand',\n    'Café déjà vu': 'cafe-deja-vu',\n    '---': '',\n}\nfor given, want in cases.items():\n    got = slugify(given)\n    assert got == want, f'{given!r}: got {got!r}, want {want!r}'\nprint('ALL PASS')\n",
            ],
            holdOut: true
        ),
        // Research (offline: the sources are workspace files).
        BenchCase(
            name: "combine_sources",
            taskType: "research",
            prompt:
                "Using the two quarterly notes in the workspace, how many features did the Kea and Tui teams ship in total, and which team went over budget? Answer in one sentence.",
            readWorkspace: true,
            files: ["kea.md": notesA, "tui.md": notesB]
        ),
        BenchCase(
            name: "cite_source",
            taskType: "research",
            prompt:
                "Which file in the workspace says how many incidents the Kea team had, and how many was it? Name the file and quote the sentence.",
            readWorkspace: true,
            files: ["kea.md": notesA, "tui.md": notesB, "readme.md": "Team notes."],
            holdOut: true
        ),
        // Writing.
        BenchCase(
            name: "bullet_summary",
            taskType: "writing",
            prompt:
                "Summarise this article in exactly three bullet points (lines starting with \"- \"), 80 words or fewer in total, and nothing else:\n\nWellington's harbour ferry trial ends\n\nThe six-month electric ferry trial between Queens Wharf and Days Bay finished on Friday. Operators said the boat carried 41,000 passengers, cut fuel costs by about two thirds and ran on time 96 percent of the time. The regional council will decide in March whether to buy two more electric ferries. Critics say the charging station at Days Bay is still too slow for a full timetable, and residents asked for later evening sailings."
        ),
        BenchCase(
            name: "formal_rewrite",
            taskType: "writing",
            prompt:
                "Rewrite this message as a short, formal email to Priya. Keep every name, the date, the time and the room; no slang or abbreviations. Reply with the email only.\n\nhey Priya - so the vendor demo is gonna be tue 14 oct at 2pm, Marco from Halcyon is running it. can u book room 4b and loop in finance? thx, Sam",
            holdOut: true
        ),
        // Web research: stable facts on the live internet, through web_search and web_scrape.
        // Opt-in (the "web" suite), since it needs the web tools and a web grant.
        BenchCase(
            name: "web_scrape_heading",
            taskType: "research",
            prompt:
                "Use web_scrape on https://example.com and tell me the page's main heading, exactly as written.",
            web: true
        ),
        BenchCase(
            name: "web_search_fact",
            taskType: "research",
            prompt:
                "Use web_search to find the year the Wellington Cable Car in New Zealand opened. Reply with the year and the URL of the page you used.",
            web: true
        ),
        BenchCase(
            name: "web_search_then_scrape",
            taskType: "research",
            prompt:
                "Find the official website of the Rust programming language with web_search, then web_scrape its home page. Reply with the site's URL and the page's main tagline.",
            holdOut: true,
            web: true
        ),
    ]
}

// MARK: Results and statistics

/// One case run once with one configuration. Content-free: numbers, names and a short error,
/// never prompts or outputs.
public struct CaseRun: Sendable, Equatable, Codable {
    public var name: String
    public var taskType: String
    public var holdOut: Bool
    /// Index into the run's configurations.
    public var config: Int
    public var `repeat`: Int
    public var pass: Bool
    public var error: String?
    public var wallMS: Int
    public var firstTokenMS: Int?
    public var completionTokens: Int?
    public var decodeMS: Int
    public var toolCalls: Int
    /// The batch this run belonged to; every configuration runs the same batches in turn.
    public var batch: Int
    /// How long this configuration took for the whole batch.
    public var batchMS: Int
    /// turn-tokens (D-096): completion tokens of each model turn, in order (one for a
    /// model-only case). Optional so older reports still decode.
    public var turnTokens: [Int]? = nil
}

/// turn-tokens (D-096): how long model turns ran, against the output limit they had.
public struct TurnLengths: Sendable, Equatable {
    public let turns: Int
    public let p50: Int
    public let p90: Int
    public let p95: Int
    public let max: Int
    /// Turns that used the whole limit (within one token): cut off, often mid-reasoning.
    public let atCap: Int
    public let cap: Int

    public init(_ tokens: [Int], cap: Int) {
        let sorted = tokens.sorted()
        func rank(_ p: Double) -> Int {
            guard !sorted.isEmpty else { return 0 }
            // Nearest rank: the smallest value with at least p of the turns at or below it.
            let index = Int((p * Double(sorted.count)).rounded(.up)) - 1
            return sorted[Swift.max(0, Swift.min(sorted.count - 1, index))]
        }
        turns = sorted.count
        p50 = rank(0.5)
        p90 = rank(0.9)
        p95 = rank(0.95)
        max = sorted.last ?? 0
        atCap = sorted.filter { $0 >= cap - 1 }.count
        self.cap = cap
    }

    public var line: String {
        guard turns > 0 else { return "no turns" }
        return
            "\(turns) turns: median \(p50), p90 \(p90), p95 \(p95), max \(max) tokens; \(atCap) used the whole \(cap)"
    }
}

/// Aggregates for one configuration.
public struct ConfigSummary: Sendable, Equatable, Codable {
    public var runs = 0
    public var passes = 0
    public var holdOutRuns = 0
    public var holdOutPasses = 0
    public var medianWallMS: Int?
    public var medianFirstTokenMS: Int?
    /// Completion tokens per decode second, over runs that reported tokens.
    public var tokensPerSecond: Double?
    /// Time spent on this configuration's batches.
    public var elapsedMS: Int?
    /// Case runs finished per hour of `elapsedMS`, passed or not.
    public var tasksPerHour: Double?
    /// Completion tokens of all runs per second of `elapsedMS`.
    public var totalTokensPerSecond: Double?

    public init(
        runs: Int = 0,
        passes: Int = 0,
        holdOutRuns: Int = 0,
        holdOutPasses: Int = 0,
        medianWallMS: Int? = nil,
        medianFirstTokenMS: Int? = nil,
        tokensPerSecond: Double? = nil,
        elapsedMS: Int? = nil,
        tasksPerHour: Double? = nil,
        totalTokensPerSecond: Double? = nil
    ) {
        self.runs = runs
        self.passes = passes
        self.holdOutRuns = holdOutRuns
        self.holdOutPasses = holdOutPasses
        self.medianWallMS = medianWallMS
        self.medianFirstTokenMS = medianFirstTokenMS
        self.tokensPerSecond = tokensPerSecond
        self.elapsedMS = elapsedMS
        self.tasksPerHour = tasksPerHour
        self.totalTokensPerSecond = totalTokensPerSecond
    }
}

/// How B compares with A. Each part is "better", "worse" or "noise"; `overall` may also be
/// "faster" or "slower" when quality ties.
public struct Verdict: Sendable, Equatable, Codable {
    public var quality: String
    public var speed: String
    public var overall: String
    /// B's median time as a share of A's, over cases both ran (geometric mean).
    public var speedRatio: Double?
    /// "case" (median time per case) or "batch" (time per batch).
    public var speedBasis: String
    public var explanation: String

    public init(
        quality: String,
        speed: String,
        overall: String,
        speedRatio: Double? = nil,
        speedBasis: String = "case",
        explanation: String = ""
    ) {
        self.quality = quality
        self.speed = speed
        self.overall = overall
        self.speedRatio = speedRatio
        self.speedBasis = speedBasis
        self.explanation = explanation
    }
}

public enum BenchStats {
    static func median(_ values: [Int]) -> Int? {
        let sorted = values.sorted()
        let n = sorted.count
        if n == 0 { return nil }
        return n % 2 == 1 ? sorted[n / 2] : (sorted[n / 2 - 1] + sorted[n / 2]) / 2
    }

    public static func summarise(_ runs: [CaseRun], config: Int) -> ConfigSummary {
        let mine = runs.filter { $0.config == config }
        let known = mine.compactMap { r in r.completionTokens.map { ($0, r.decodeMS) } }
        let tokens = known.reduce(0) { $0 + $1.0 }
        let decode = known.reduce(0) { $0 + $1.1 }
        let elapsed = batchTimes(runs, config: config).values.reduce(0, +)
        let allTokens = mine.compactMap(\.completionTokens).reduce(0, +)
        let perSecond = { (n: Double) in elapsed > 0 ? n * 1000 / Double(elapsed) : nil }
        return ConfigSummary(
            runs: mine.count,
            passes: mine.filter(\.pass).count,
            holdOutRuns: mine.filter(\.holdOut).count,
            holdOutPasses: mine.filter { $0.holdOut && $0.pass }.count,
            // BUG-08: a case that errored before it ran has no time to count.
            medianWallMS: median(mine.filter { $0.error == nil }.map(\.wallMS)),
            medianFirstTokenMS: median(mine.compactMap(\.firstTokenMS)),
            tokensPerSecond: decode > 0 ? Double(tokens) * 1000 / Double(decode) : nil,
            elapsedMS: elapsed > 0 ? elapsed : nil,
            tasksPerHour: perSecond(Double(mine.count) * 3600),
            totalTokensPerSecond: perSecond(Double(allTokens))
        )
    }

    /// Each batch's time for one configuration.
    static func batchTimes(_ runs: [CaseRun], config: Int) -> [Int: Int] {
        var times: [Int: Int] = [:]
        for r in runs where r.config == config && r.batchMS > 0 { times[r.batch] = r.batchMS }
        return times
    }

    /// Wilson score interval (95%) for a pass rate.
    static func wilson(passes: Int, runs: Int) -> (low: Double, high: Double) {
        if runs == 0 { return (0, 1) }
        let (n, p, z) = (Double(runs), Double(passes) / Double(runs), 1.96)
        let centre = (p + z * z / (2 * n)) / (1 + z * z / n)
        let margin = z * ((p * (1 - p) + z * z / (4 * n)) / n).squareRoot() / (1 + z * z / n)
        return (centre - margin, centre + margin)
    }

    /// B (config 1) against A (config 0). Quality: B's pass rate is better or worse only when the
    /// 95% intervals do not overlap. Speed: per case both ran, B's median time over A's; faster
    /// only when the geometric mean is under 0.9 and at least three quarters of at least three
    /// cases agree (slower likewise above 1.1). Quality decides; speed only breaks a tie. With
    /// `byBatch` speed pairs whole batches instead, so it measures throughput.
    public static func compare(_ runs: [CaseRun], byBatch: Bool) -> Verdict {
        let (a, b) = (summarise(runs, config: 0), summarise(runs, config: 1))
        let (aw, bw) = (wilson(passes: a.passes, runs: a.runs), wilson(passes: b.passes, runs: b.runs))
        let quality = bw.low > aw.high ? "better" : bw.high < aw.low ? "worse" : "noise"
        let ratios: [Double]
        if byBatch {
            let (aTimes, bTimes) = (batchTimes(runs, config: 0), batchTimes(runs, config: 1))
            ratios = aTimes.keys.sorted().compactMap { batch in
                bTimes[batch].map { Double($0) / Double(aTimes[batch]!) }
            }
        } else {
            ratios = Set(runs.map(\.name)).sorted().compactMap { name in
                let time = { (config: Int) in
                    median(runs.filter { $0.config == config && $0.name == name }.map(\.wallMS))
                }
                guard let x = time(0), let y = time(1), x > 0, y > 0 else { return nil }
                return Double(y) / Double(x)
            }
        }
        let unit = byBatch ? "batch" : "case"
        let ratio = ratios.isEmpty ? nil : exp(ratios.map { log($0) }.reduce(0, +) / Double(ratios.count))
        let agree = { (faster: Bool) in
            ratios.filter { faster ? $0 < 1 : $0 > 1 }.count * 4 >= ratios.count * 3
        }
        let speed: String
        if let r = ratio, ratios.count >= 3, r < 0.9, agree(true) {
            speed = "better"
        } else if let r = ratio, ratios.count >= 3, r > 1.1, agree(false) {
            speed = "worse"
        } else {
            speed = "noise"
        }
        let overall =
            switch (quality, speed) {
            case ("noise", "better"): "faster"
            case ("noise", "worse"): "slower"
            default: quality
            }
        let pct = { (x: Double) in String(format: "%.0f%%", x * 100) }
        let qualityText =
            switch quality {
            case "better": "B passes more, beyond noise"
            case "worse": "B passes less, beyond noise"
            default: "the difference is within noise (more repeats narrow it)"
            }
        let speedText =
            switch speed {
            case "better": "faster, beyond noise"
            case "worse": "slower, beyond noise"
            default: "within noise"
            }
        let explanation =
            "Pass rate A \(a.passes)/\(a.runs) (\(pct(Double(a.passes) / Double(max(a.runs, 1))))), "
            + "B \(b.passes)/\(b.runs) (\(pct(Double(b.passes) / Double(max(b.runs, 1))))): \(qualityText). "
            + (ratio.map { "B takes \(pct($0)) of A's time per \(unit) (\(speedText))." }
                ?? "No case ran under both, so speed is not compared.")
        return Verdict(
            quality: quality,
            speed: speed,
            overall: overall,
            speedRatio: ratio,
            speedBasis: unit,
            explanation: explanation
        )
    }
}
