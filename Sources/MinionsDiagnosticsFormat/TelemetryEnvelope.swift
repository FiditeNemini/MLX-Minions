import Foundation

/// What a telemetry record is about; each category is one JSONL file per launch (spec §4).
public enum TelemetryCategory: String, Codable, Sendable, CaseIterable {
    case scheduler, runs, tools, model, transcripts, benchmarks, sandbox, web, messaging, ui, audit, oslog

    /// The file the category's records go to. Transcripts are one file per task.
    public var fileName: String { "\(rawValue).jsonl" }

    public func fileName(task: UUID?) -> String {
        guard self == .transcripts, let task else { return fileName }
        return "transcripts/\(task.uuidString).jsonl"
    }
}

/// One telemetry record: the common envelope every JSONL line carries (spec §4). `mono` is
/// `ContinuousClock` nanoseconds since launch, for ordering across files; `corr` follows one task
/// through scheduler → run → tool → model. Ids that don't apply are written as `null`, so every
/// line has the same keys.
public struct TelemetryEnvelope: Codable, Hashable, Sendable {
    public static let currentVersion = 1

    public var v: Int
    public var ts: String
    public var mono: UInt64
    public var cat: TelemetryCategory
    public var event: String
    public var task: UUID?
    public var run: UUID?
    public var agent: UUID?
    public var corr: String?
    public var data: [String: DiagnosticValue]

    public init(
        ts: String,
        mono: UInt64,
        cat: TelemetryCategory,
        event: String,
        task: UUID? = nil,
        run: UUID? = nil,
        agent: UUID? = nil,
        corr: String? = nil,
        data: [String: DiagnosticValue] = [:]
    ) {
        self.v = Self.currentVersion
        self.ts = ts
        self.mono = mono
        self.cat = cat
        self.event = event
        self.task = task
        self.run = run
        self.agent = agent
        self.corr = corr
        self.data = data
    }

    public enum FormatError: Error, Equatable {
        case unsupportedVersion(Int)
        case notOneLine
    }

    private enum Keys: String, CodingKey { case v, ts, mono, cat, event, task, run, agent, corr, data }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        v = try c.decode(Int.self, forKey: .v)
        guard v == Self.currentVersion else { throw FormatError.unsupportedVersion(v) }
        ts = try c.decode(String.self, forKey: .ts)
        mono = try c.decode(UInt64.self, forKey: .mono)
        cat = try c.decode(TelemetryCategory.self, forKey: .cat)
        event = try c.decode(String.self, forKey: .event)
        task = try c.decodeIfPresent(UUID.self, forKey: .task)
        run = try c.decodeIfPresent(UUID.self, forKey: .run)
        agent = try c.decodeIfPresent(UUID.self, forKey: .agent)
        corr = try c.decodeIfPresent(String.self, forKey: .corr)
        data = try c.decodeIfPresent([String: DiagnosticValue].self, forKey: .data) ?? [:]
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(v, forKey: .v)
        try c.encode(ts, forKey: .ts)
        try c.encode(mono, forKey: .mono)
        try c.encode(cat, forKey: .cat)
        try c.encode(event, forKey: .event)
        try c.encode(task, forKey: .task)
        try c.encode(run, forKey: .run)
        try c.encode(agent, forKey: .agent)
        try c.encode(corr, forKey: .corr)
        try c.encode(data, forKey: .data)
    }

    /// The record as one JSONL line (no trailing newline), keys in the envelope's order.
    public func jsonLine() throws -> String {
        // Written field by field: JSONEncoder doesn't keep key order, and the spec's records read
        // `{"v":1,"ts":…}`. Not pretty-printed, so newlines in strings stay escaped (one line).
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        func json(_ value: some Encodable) throws -> String {
            String(decoding: try encoder.encode(value), as: UTF8.self)
        }
        let fields: [(String, String)] = [
            ("v", try json(v)), ("ts", try json(ts)), ("mono", try json(mono)), ("cat", try json(cat)),
            ("event", try json(event)), ("task", try json(task)), ("run", try json(run)),
            ("agent", try json(agent)), ("corr", try json(corr)), ("data", try json(data)),
        ]
        return "{" + fields.map { "\"\($0.0)\":\($0.1)" }.joined(separator: ",") + "}"
    }

    public init(jsonLine: String) throws {
        guard !jsonLine.contains("\n") else { throw FormatError.notOneLine }
        self = try JSONDecoder().decode(Self.self, from: Data(jsonLine.utf8))
    }
}
