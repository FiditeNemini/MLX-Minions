import Foundation
import MinionsCore
import Synchronization

// p8-tuner (RT-005, D-048; behavioural spec: Minions' M3 tuner). On demand, a local "tuner" model
// sees a content-free brief for one model and kind of work — the current profile, and earlier
// proposals with their non-hold-out numbers — and proposes ONE change from an allowlist, within
// bounds. The benchmark decides (the type's suite, current against candidate), never the model's
// opinion; hold-out cases are never shown to the tuner and the candidate may not pass fewer of
// them. A change that wins waits for the user's approval; approving saves a new profile version.
// The tuner can never touch grants, tools, the benchmark, the hold-out set or this allowlist.

/// What the tuner may change: model-profile settings only.
public enum TunerKnob: String, Codable, CaseIterable, Sendable {
    case temperature
    case topP = "top_p"
    case topK = "top_k"
    case minP = "min_p"
    case repetitionPenalty = "repetition_penalty"
    case maxTokens = "max_tokens"
    /// The text added to the system prompt.
    case prompt

    /// The allowed range, for the brief and the check.
    public var bounds: ClosedRange<Double>? {
        switch self {
        case .temperature: 0...1.5
        case .topP: 0.5...1
        case .topK: 1...200
        case .minP: 0...0.3
        case .repetitionPenalty: 1...1.3
        case .maxTokens: 512...32_768
        case .prompt: nil
        }
    }

    var isInteger: Bool { self == .topK || self == .maxTokens }

    public static let maxPromptBytes = 2048

    /// What the app uses when a profile leaves the value unset, as the brief states it.
    var unsetMeaning: String {
        switch self {
        case .temperature: "the app's default (0.6)"
        case .maxTokens:
            "the app's default (8192 per turn, at most a quarter of the context window; "
                + "a turn that spends it all thinking gets a bigger try)"
        case .prompt: "none"
        default: "the model's default"
        }
    }
}

public enum TunerValue: Codable, Hashable, Sendable {
    case number(Double)
    case text(String)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let number = try? container.decode(Double.self) {
            self = .number(number)
        } else {
            self = .text(try container.decode(String.self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .number(let n): try container.encode(n)
        case .text(let t): try container.encode(t)
        }
    }
}

public enum TunerError: Error, Equatable, LocalizedError {
    case invalid(String)
    case notFound
    case notPending

    public var errorDescription: String? {
        switch self {
        case .invalid(let why): why
        case .notFound: "That proposal no longer exists."
        case .notPending: "That proposal has already been decided."
        }
    }
}

/// One allowlisted change.
public struct TunerChange: Codable, Hashable, Sendable {
    public var knob: TunerKnob
    public var value: TunerValue

    public init(knob: TunerKnob, value: TunerValue) {
        self.knob = knob
        self.value = value
    }

    /// The candidate settings, or why the change isn't allowed (out of bounds, wrong kind of
    /// value, or no change at all).
    public func apply(to settings: GenerationSettings) throws(TunerError) -> GenerationSettings {
        var out = settings
        switch (knob, value) {
        case (.prompt, .text(let text)):
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.utf8.count <= TunerKnob.maxPromptBytes else {
                throw .invalid("The prompt addition is limited to \(TunerKnob.maxPromptBytes) bytes.")
            }
            out.prompt = text
        case (.prompt, .number):
            throw .invalid("prompt takes text.")
        case (_, .text):
            throw .invalid("\(knob.rawValue) takes a number.")
        case (_, .number(let n)):
            guard let bounds = knob.bounds, bounds.contains(n), n.isFinite else {
                throw .invalid("\(knob.rawValue) must be within \(Self.format(knob.bounds!, knob)).")
            }
            if knob.isInteger, n.rounded() != n { throw .invalid("\(knob.rawValue) takes a whole number.") }
            switch knob {
            case .temperature: out.temperature = n
            case .topP: out.topP = n
            case .topK: out.topK = Int(n)
            case .minP: out.minP = n
            case .repetitionPenalty: out.repetitionPenalty = n
            case .maxTokens: out.maxTokens = Int(n)
            case .prompt: break
            }
        }
        guard out != settings else { throw .invalid("That is the current value: propose a change.") }
        do { try out.validate() } catch { throw .invalid(error.localizedDescription) }
        return out
    }

    /// "temperature 0.6 → 0.3", for notes and the inbox.
    public func describe(from settings: GenerationSettings) -> String {
        "\(knob.rawValue) \(Self.show(Self.current(knob, settings))) → \(Self.show(value, knob))"
    }

    static func current(_ knob: TunerKnob, _ s: GenerationSettings) -> TunerValue? {
        switch knob {
        case .temperature: s.temperature.map(TunerValue.number)
        case .topP: s.topP.map(TunerValue.number)
        case .topK: s.topK.map { .number(Double($0)) }
        case .minP: s.minP.map(TunerValue.number)
        case .repetitionPenalty: s.repetitionPenalty.map(TunerValue.number)
        case .maxTokens: s.maxTokens.map { .number(Double($0)) }
        case .prompt: s.prompt.isEmpty ? nil : .text(s.prompt)
        }
    }

    static func show(_ value: TunerValue?, _ knob: TunerKnob? = nil) -> String {
        switch value {
        case nil: "default"
        case .number(let n)?:
            knob?.isInteger == true || n.rounded() == n && abs(n) >= 1 ? String(Int(n)) : String(n)
        case .text(let t)?: t.isEmpty ? "(none)" : "\u{201C}\(t.prefix(60))\(t.count > 60 ? "…" : "")\u{201D}"
        }
    }

    static func format(_ bounds: ClosedRange<Double>, _ knob: TunerKnob) -> String {
        "\(show(.number(bounds.lowerBound), knob))–\(show(.number(bounds.upperBound), knob))"
    }
}

public enum TuningStatus: String, Codable, CaseIterable, Sendable {
    /// Won the benchmark; waits for the user.
    case pending
    /// Lost or tied: kept as history for the tuner.
    case notBetter = "not_better"
    case approved
    case rejected
    /// The profile changed after the proposal was measured.
    case outOfDate = "out_of_date"
}

/// The benchmark behind a proposal: current (A) against candidate (B). Content-free.
public struct TuningEvidence: Codable, Equatable, Sendable {
    public var current: ConfigSummary
    public var candidate: ConfigSummary
    public var verdict: Verdict?
    public var repeats: Int

    public init(current: ConfigSummary, candidate: ConfigSummary, verdict: Verdict?, repeats: Int) {
        self.current = current
        self.candidate = candidate
        self.verdict = verdict
        self.repeats = repeats
    }
}

public struct TuningProposal: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var model: String
    public var taskType: TaskType
    /// The settings the change was made to and measured against (the current profile then).
    public var base: GenerationSettings
    public var change: TunerChange
    public var rationale: String
    public var evidence: TuningEvidence
    public var status: TuningStatus
    public var createdAt: Date
    public var decidedAt: Date?
    /// A rollback proposal (from the watch on real tasks): approving restores these settings.
    /// `base` is then the tuned settings it undoes, and `change` the change being undone.
    public var restore: GenerationSettings?
    /// The approved proposal a rollback undoes.
    public var rollbackOf: UUID?

    public init(
        id: UUID = UUID(),
        model: String,
        taskType: TaskType,
        base: GenerationSettings,
        change: TunerChange,
        rationale: String,
        evidence: TuningEvidence,
        status: TuningStatus,
        createdAt: Date = Date(),
        decidedAt: Date? = nil,
        restore: GenerationSettings? = nil,
        rollbackOf: UUID? = nil
    ) {
        self.restore = restore
        self.rollbackOf = rollbackOf
        self.id = id
        self.model = model
        self.taskType = taskType
        self.base = base
        self.change = change
        self.rationale = rationale
        self.evidence = evidence
        self.status = status
        self.createdAt = createdAt
        self.decidedAt = decidedAt
    }

    public var summary: String {
        guard let restore else { return change.describe(from: base) }
        return "Undo " + change.describe(from: restore)
    }
}

public protocol TuningStore: Sendable {
    /// Newest first.
    func proposals() async throws -> [TuningProposal]
    func insert(_ proposal: TuningProposal) async throws
    /// Moves a pending proposal to `status` (approved, rejected or out of date).
    func decide(id: UUID, status: TuningStatus) async throws -> TuningProposal
}

// MARK: - The gate

public enum TuningGate {
    /// B wins when its quality is better, or it is faster with quality within noise; quality is
    /// never worse; and it passes no fewer hold-out cases than A (the Goodhart guard).
    public static func accept(_ evidence: TuningEvidence) -> Bool {
        guard let verdict = evidence.verdict, verdict.quality != "worse",
            evidence.candidate.holdOutPasses >= evidence.current.holdOutPasses
        else { return false }
        return verdict.quality == "better" || verdict.overall == "faster"
    }
}

// MARK: - The brief and the reply

public enum TunerPrompt {
    public static let maxTokens = 4096

    static let system = """
        You tune how a local language model is driven for one kind of work in MLX-Minions. You see the current settings and earlier proposals with their benchmark results; you never see task content.
        Propose exactly ONE change that is likely to improve the benchmark pass rate, or keep it and make answers faster. Do not repeat a change that was already tried with the same value. When the brief includes what earlier tuning learned, build on what helped and do not retry what did not help or what the user rejected.

        Fields you may change, with their allowed ranges:
        - temperature: 0 to 1.5
        - top_p: 0.5 to 1
        - top_k: whole number 1 to 200
        - min_p: 0 to 0.3
        - repetition_penalty: 1 to 1.3
        - max_tokens: whole number 512 to 32768 (the limit per model turn)
        - prompt: text added to the system prompt, at most 2048 bytes (general guidance only, e.g. on format or checking work); an empty string removes it

        Reply with ONLY one JSON object, no code fences or commentary:
        {"field": "<one field name above>", "value": <number, or a string for prompt>, "cause": "the problem you think the current settings cause, one sentence", "rationale": "one or two sentences, at most 300 characters"}
        For example (an example of the shape only, not a suggestion):
        {"field": "top_p", "value": 0.9, "cause": "Answers sometimes wander off the requested format.", "rationale": "A slightly narrower top_p may keep answers on format."}
        """

    /// The content-free brief: settings and earlier proposals' numbers, hold-out cases removed.
    public static func messages(
        model: String,
        type: TaskType,
        current: GenerationSettings,
        history: [TuningProposal],
        memory: String = "",
        retryReason: String? = nil
    ) -> [ChatMessage] {
        var lines = ["Model: \(model)", "Kind of work: \(type.rawValue)", "", "Current settings:"]
        for knob in TunerKnob.allCases {
            let value = TunerChange.current(knob, current)
            lines.append(
                "- \(knob.rawValue): \(value.map { TunerChange.show($0, knob) } ?? "unset (\(knob.unsetMeaning))")"
            )
        }
        let earlier = history.filter { $0.model == model && $0.taskType == type }.prefix(10)
        lines.append("")
        if earlier.isEmpty {
            lines.append("Earlier proposals: none.")
        } else {
            lines.append("Earlier proposals, newest first (benchmark passes excluding hold-out cases):")
            for p in earlier {
                let (a, b) = (visible(p.evidence.current), visible(p.evidence.candidate))
                lines.append(
                    "- \(p.summary): \(p.status.rawValue); current \(a.passes)/\(a.runs) in \(ms(p.evidence.current.medianWallMS)), candidate \(b.passes)/\(b.runs) in \(ms(p.evidence.candidate.medianWallMS))"
                )
            }
        }
        // SE-001b: the model's improvement memory (ImprovementMemory.digest: never held-out results).
        if !memory.isEmpty {
            lines += [
                "",
                "What earlier tuning of this model and kind of work learned (causes, newest first; passes exclude hold-out cases):",
                memory,
            ]
        }
        if let retryReason {
            lines += [
                "",
                "Your previous reply could not be used: \(retryReason) Reply again with one valid JSON object.",
            ]
        }
        return [
            ChatMessage(role: .system, content: system),
            ChatMessage(role: .user, content: lines.joined(separator: "\n")),
        ]
    }

    /// Passes and runs without the hold-out cases.
    static func visible(_ s: ConfigSummary) -> (passes: Int, runs: Int) {
        (s.passes - s.holdOutPasses, s.runs - s.holdOutRuns)
    }

    static func ms(_ value: Int?) -> String {
        value.map { String(format: "%.1f s median", Double($0) / 1000) } ?? "unknown time"
    }

    /// The tuner's reply: one JSON object, checked field by field. Any model can be the tuner
    /// (UAT 24 Nov), so harmless variations are accepted: any case or separator in the field name
    /// and the common aliases (`TunerKnob.named`), a quoted number, and the shorthand with the
    /// field as the key (`{"temperature": 0.4, "rationale": …}`). Everything is still range-checked
    /// when applied; a refusal quotes what was sent, so a new tuner's habits are easy to see.
    public static func parse(_ text: String) throws(TunerError) -> (TunerChange, String) {
        let visible =
            text.range(of: "</think>", options: .backwards).map { String(text[$0.upperBound...]) } ?? text
        guard let start = visible.firstIndex(of: "{"), let end = visible.lastIndex(of: "}"), start < end,
            let data = String(visible[start...end]).data(using: .utf8),
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { throw .invalid("The reply was not one JSON object (it began: \(quote(visible, 80))).") }
        let names = TunerKnob.allCases.map(\.rawValue).joined(separator: ", ")
        let knob: TunerKnob
        let raw: Any?
        if let field = object["field"] {
            guard let name = field as? String, let named = TunerKnob.named(name) else {
                throw .invalid("\"field\" must be one of: \(names); got \(quote("\(field)", 40)).")
            }
            (knob, raw) = (named, object["value"])
        } else {
            let keyed = object.keys.compactMap { key in TunerKnob.named(key).map { ($0, key) } }
            guard keyed.count == 1, let (named, key) = keyed.first else {
                throw .invalid(
                    "\"field\" must be one of: \(names); got keys \(quote(object.keys.sorted().joined(separator: ", "), 60))."
                )
            }
            (knob, raw) = (named, object[key])
        }
        let value: TunerValue
        switch raw {
        case let text as String where knob == .prompt: value = .text(text)
        case let number as NSNumber where knob != .prompt && CFGetTypeID(number) != CFBooleanGetTypeID():
            value = .number(number.doubleValue)
        case let text as String
        where knob != .prompt && Double(text.trimmingCharacters(in: .whitespaces)) != nil:
            value = .number(Double(text.trimmingCharacters(in: .whitespaces))!)
        default:
            throw .invalid(
                knob == .prompt
                    ? "\"value\" must be a string for prompt."
                    : "\"value\" must be a number; got \(quote(raw.map { "\($0)" } ?? "nothing", 40))."
            )
        }
        let rationale = (object["rationale"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rationale.isEmpty else { throw .invalid("\"rationale\" is missing.") }
        return (TunerChange(knob: knob, value: value), String(rationale.prefix(400)))
    }

    /// SE-001b: the root cause the tuner named (`"cause"`), if any; one line, at most 300 bytes.
    public static func cause(_ text: String) -> String? {
        let visible =
            text.range(of: "</think>", options: .backwards).map { String(text[$0.upperBound...]) } ?? text
        guard let start = visible.firstIndex(of: "{"), let end = visible.lastIndex(of: "}"), start < end,
            let data = String(visible[start...end]).data(using: .utf8),
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let cause = object["cause"] as? String
        else { return nil }
        let line = cause.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return nil }
        var out = ""
        for character in line {
            guard out.utf8.count + String(character).utf8.count <= 300 else { break }
            out.append(character)
        }
        return out
    }

    /// A short, one-line excerpt of model output for a message.
    static func quote(_ text: String, _ limit: Int) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        if line.isEmpty { return "nothing" }
        return "\"" + (line.count > limit ? String(line.prefix(limit - 1)) + "…" : line) + "\""
    }
}

extension TunerKnob {
    /// The knob a tuner meant: case, spaces, hyphens and camelCase don't matter, and a few common
    /// names from other runtimes are understood. Nil for anything else.
    public static func named(_ name: String) -> TunerKnob? {
        var key = ""
        for scalar in name.trimmingCharacters(in: .whitespaces).unicodeScalars {
            if CharacterSet.uppercaseLetters.contains(scalar), !key.isEmpty, key.last != "_" { key += "_" }
            if scalar == "-" || scalar == " " || scalar == "." {
                if !key.isEmpty, key.last != "_" { key += "_" }
            } else {
                key += String(scalar).lowercased()
            }
        }
        if let exact = TunerKnob(rawValue: key) { return exact }
        switch key {
        case "temp": return .temperature
        case "topp", "nucleus": return .topP
        case "topk": return .topK
        case "minp": return .minP
        case "repeat_penalty", "repetitionpenalty", "rep_penalty": return .repetitionPenalty
        case "max_new_tokens", "maxtokens", "num_predict", "max_length", "max_tokens_per_turn":
            return .maxTokens
        case "system_prompt", "prompt_addition", "system", "instructions", "system_prompt_addition":
            return .prompt
        default: return nil
        }
    }
}

// MARK: - A run

/// Sends every request to one installed model (the library routes by id).
public struct PinnedModel: ChatModel {
    let base: any ChatModel
    let id: String

    public init(_ base: any ChatModel, id: String) {
        self.base = base
        self.id = id
    }

    public var modelName: String { id }

    public func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        var pinned = request
        pinned.modelID = id
        return base.generate(pinned)
    }

    public func contextWindow(for modelID: String?) async -> Int? { await base.contextWindow(for: id) }
}

public enum TuningProgress: Sendable, Equatable {
    case asking
    case benchmarking(done: Int, of: Int)
}

/// One tuning run: ask, check, measure, record. Nothing is applied: a winning proposal waits.
public struct TuningRun: Sendable {
    let tuner: any ChatModel
    let target: any ChatModel
    let modelID: String
    let profiles: any ModelProfileStore
    let proposals: any TuningStore
    /// Fresh stores per loop case; nil runs only the suite's model-only cases.
    let benchStores: (@Sendable () throws -> EngineStores)?
    let sandbox: (any SandboxRuntime)?
    let repeats: Int
    /// SE-001b: read before asking, written after measuring; nil keeps the Tuner as before.
    let memory: (any ImprovementMemoryStore)?

    /// `tuner` and `target` should already route to their models (`PinnedModel`).
    public init(
        tuner: any ChatModel,
        target: any ChatModel,
        modelID: String,
        profiles: any ModelProfileStore,
        proposals: any TuningStore,
        benchStores: (@Sendable () throws -> EngineStores)?,
        sandbox: (any SandboxRuntime)? = nil,
        repeats: Int = 2,
        memory: (any ImprovementMemoryStore)? = nil
    ) {
        self.memory = memory
        self.tuner = tuner
        self.target = target
        self.modelID = modelID
        self.profiles = profiles
        self.proposals = proposals
        self.benchStores = benchStores
        self.sandbox = sandbox
        self.repeats = max(1, repeats)
    }

    public func propose(type: TaskType, progress: @escaping @Sendable (TuningProgress) -> Void = { _ in })
        async throws -> TuningProposal
    {
        let base = try await profiles.current(for: modelID, type: type)?.settings ?? GenerationSettings()
        let history = try await proposals.proposals()
        var digest = ""
        if let memory {
            digest = try await ImprovementMemory.digest(
                scope: Self.scope(modelID, type),
                memory: memory,
                limit: 20
            )
        }
        progress(.asking)
        var reason: String?
        var picked: (TunerChange, String, GenerationSettings)?
        var cause: String?
        for _ in 0..<2 where picked == nil {
            try Task.checkCancellation()
            let text = try await ask(
                TunerPrompt.messages(
                    model: modelID,
                    type: type,
                    current: base,
                    history: history,
                    memory: digest,
                    retryReason: reason
                )
            )
            do {
                let (change, rationale) = try TunerPrompt.parse(text)
                cause = TunerPrompt.cause(text)
                if history.contains(where: {
                    $0.model == modelID && $0.taskType == type && $0.base == base && $0.change == change
                }) {
                    throw TunerError.invalid("That change was already tried from these settings.")
                }
                picked = (change, rationale, try change.apply(to: base))
            } catch let error as TunerError {
                reason = error.localizedDescription
            }
        }
        guard let (change, rationale, candidate) = picked else {
            throw TunerError.invalid("The tuner gave no usable change twice (\(reason ?? "")). Try again.")
        }

        let cases = BenchCase.suite(type.rawValue).count * repeats * 2
        let counter = Counter()
        let runner = BenchRunner(
            configs: [
                BenchConfig(label: "current", model: target, settings: base),
                BenchConfig(label: "candidate", model: target, settings: candidate),
            ],
            suite: type.rawValue,
            repeats: repeats,
            stores: benchStores,
            sandbox: sandbox
        )
        let report = try await runner.run { _, _ in progress(.benchmarking(done: counter.next(), of: cases)) }
        let evidence = TuningEvidence(
            current: report.summaries[0],
            candidate: report.summaries[1],
            verdict: report.verdict,
            repeats: repeats
        )
        let proposal = TuningProposal(
            model: modelID,
            taskType: type,
            base: base,
            change: change,
            rationale: rationale,
            evidence: evidence,
            status: TuningGate.accept(evidence) ? .pending : .notBetter
        )
        try await proposals.insert(proposal)
        if let memory {
            try await Self.remember(proposal, cause: cause, proposer: tuner.modelName, memory: memory)
        }
        return proposal
    }

    /// The memory's scope for a model and kind of work.
    public static func scope(_ modelID: String, _ type: TaskType) -> ImprovementScope {
        .model(id: modelID, taskType: type.rawValue)
    }

    /// SE-001b: a measured proposal as an attempt (same id), so the user's decision on the card
    /// decides it. Observed = the benchmark without hold-out cases; hold-out is stored apart and
    /// never reaches a proposer (`ImprovementMemory.digest`).
    public static func remember(
        _ proposal: TuningProposal,
        cause: String?,
        proposer: String,
        memory: any ImprovementMemoryStore
    ) async throws {
        let (a, b) = (
            TunerPrompt.visible(proposal.evidence.current), TunerPrompt.visible(proposal.evidence.candidate)
        )
        let named = cause?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        _ = try await memory.record([
            NewImprovementAttempt(
                scope: scope(proposal.model, proposal.taskType),
                rootCause: named.isEmpty ? proposal.summary : named,
                target: .modelSettings,
                change: proposal.summary,
                prediction: ImprovementPrediction(),
                observed: ImprovementObservation(
                    basePassed: a.passes,
                    passed: b.passes,
                    total: b.runs,
                    fixed: [],
                    broken: [],
                    heldOutPassed: proposal.evidence.candidate.holdOutPasses,
                    heldOutTotal: proposal.evidence.candidate.holdOutRuns
                ),
                decision: proposal.status == .pending ? .pending : .discarded,
                provenance: ImprovementProvenance(
                    proposerModel: proposer,
                    workerModel: proposal.model,
                    evaluation: "bench: \(proposal.taskType.rawValue)",
                    round: 1
                ),
                id: proposal.id
            )
        ])
    }

    private func ask(_ messages: [ChatMessage]) async throws -> String {
        var text = ""
        for try await event in tuner.generate(
            GenerationRequest(messages: messages, maxTokens: TunerPrompt.maxTokens)
        ) {
            if case .text(let piece) = event { text += piece }
        }
        return text
    }

    private final class Counter: Sendable {
        private let value = Mutex(0)
        func next() -> Int {
            value.withLock {
                $0 += 1
                return $0
            }
        }
    }
}

// MARK: - Decisions

public enum TuningDecision {
    /// Saves the candidate as the next profile version for the proposal's model and type, unless
    /// the profile changed since it was measured (then the proposal is out of date).
    public static func approve(
        _ id: UUID,
        proposals: any TuningStore,
        profiles: any ModelProfileStore,
        memory: (any ImprovementMemoryStore)? = nil
    ) async throws -> TuningProposal {
        guard let proposal = try await proposals.proposals().first(where: { $0.id == id }) else {
            throw TunerError.notFound
        }
        guard proposal.status == .pending else { throw TunerError.notPending }
        let now =
            try await profiles.current(for: proposal.model, type: proposal.taskType)?.settings
            ?? GenerationSettings()
        guard now == proposal.base else {
            return try await proposals.decide(id: id, status: .outOfDate)
        }
        _ = try await profiles.save(
            ModelProfile(
                model: proposal.model,
                taskType: proposal.taskType,
                settings: try proposal.restore ?? proposal.change.apply(to: proposal.base),
                note: String("Tuner: \(proposal.summary)".prefix(512))
            )
        )
        let decided = try await proposals.decide(id: id, status: .approved)
        await record(id, .accepted, memory)
        return decided
    }

    public static func reject(
        _ id: UUID,
        proposals: any TuningStore,
        memory: (any ImprovementMemoryStore)? = nil
    ) async throws -> TuningProposal {
        let decided = try await proposals.decide(id: id, status: .rejected)
        await record(id, .rejected, memory)
        return decided
    }

    /// SE-001b: the proposal's attempt takes the user's decision. Proposals made before the
    /// memory (or rollbacks) have no attempt; that is not an error.
    private static func record(
        _ id: UUID,
        _ decision: ImprovementDecision,
        _ memory: (any ImprovementMemoryStore)?
    )
        async
    {
        try? await memory?.decide(attemptID: id, decision)
    }
}

// MARK: - Rollback watch

/// After tasks finish: for each approved tuner change that is still the current profile, real
/// tasks of that model and kind run with it are compared with those run with the settings it
/// replaced — completed against failed, cancelled aside, at least `minimum` on each side. A
/// completion rate lower beyond noise (95% Wilson intervals apart) adds ONE rollback proposal to
/// the inbox; approving it restores the earlier settings as a new version. Never automatic.
public enum TuningRollback {
    public static let minimum = 10

    public static func watch(
        tasks: [TaskRecord],
        proposals: any TuningStore,
        profiles: any ModelProfileStore,
        minimum: Int = minimum
    ) async throws -> [TuningProposal] {
        let all = try await proposals.proposals()
        let undone = Set(all.compactMap(\.rollbackOf))
        var made: [TuningProposal] = []
        for approved in all
        where approved.status == .approved && approved.restore == nil && !undone.contains(approved.id) {
            guard let tuned = try? approved.change.apply(to: approved.base),
                try await profiles.current(for: approved.model, type: approved.taskType)?.settings == tuned
            else { continue }
            func outcomes(_ settings: GenerationSettings) -> ConfigSummary {
                let mine = tasks.filter {
                    $0.modelID == approved.model && $0.taskType == approved.taskType
                        && ($0.modelProfile?.settings ?? GenerationSettings()) == settings
                        && ($0.state == .completed || $0.state == .failed)
                }
                return ConfigSummary(runs: mine.count, passes: mine.filter { $0.state == .completed }.count)
            }
            let (before, after) = (outcomes(approved.base), outcomes(tuned))
            guard before.runs >= minimum, after.runs >= minimum else { continue }
            let (b, a) = (
                BenchStats.wilson(passes: before.passes, runs: before.runs),
                BenchStats.wilson(passes: after.passes, runs: after.runs)
            )
            guard a.high < b.low else { continue }
            let rollback = TuningProposal(
                model: approved.model,
                taskType: approved.taskType,
                base: tuned,
                change: approved.change,
                rationale:
                    "Since this change, \(after.passes) of \(after.runs) tasks completed, against \(before.passes) of \(before.runs) before it.",
                evidence: TuningEvidence(
                    current: before,
                    candidate: after,
                    verdict: Verdict(
                        quality: "worse",
                        speed: "noise",
                        overall: "worse",
                        explanation: "Real tasks, not the benchmark."
                    ),
                    repeats: 1
                ),
                status: .pending,
                restore: approved.base,
                rollbackOf: approved.id
            )
            try await proposals.insert(rollback)
            made.append(rollback)
        }
        return made
    }
}
