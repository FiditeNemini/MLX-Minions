import Foundation
import MinionsCore
import MinionsDiagnosticsFormat

extension DiagnosticValue {
    /// The value as short display text.
    public var text: String {
        switch self {
        case .string(let s): s
        case .int(let i): String(i)
        case .double(let d): String(d)
        case .bool(let b): b ? "true" : "false"
        case .null: "null"
        default:
            (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
    }

    public var integer: Int64? {
        if case .int(let i) = self { return i }
        return nil
    }
}

extension TelemetryEnvelope {
    public subscript(_ key: String) -> String? { data[key]?.text }
}

/// The views the reader's pages are built from (spec §6), worked out once when a bundle opens.
public struct BundleIndex: Sendable {
    public struct RunSummary: Sendable, Identifiable {
        public var id: UUID
        public var agentName: String
        public var model: String
        public var started: String
        public var cause: String?
        public var reason: String?
        public var records: [BundleRecord]
    }

    public struct TaskSummary: Sendable, Identifiable {
        public var id: UUID
        public var corr: String
        public var runs: [RunSummary]
        public var records: [BundleRecord]
    }

    public struct ToolCall: Sendable, Identifiable {
        public var id: String
        public var task: UUID?
        public var agent: UUID?
        public var tool: String
        public var outcome: String
        public var ms: Int64
        public var args: String
        public var result: String
        public var ts: String
        public var record: BundleRecord
    }

    /// One model generation (`model`/`generated`), for the Model page's charts.
    public struct Generation: Sendable, Identifiable {
        public var id: String { record.id }
        public var record: BundleRecord
        /// Seconds since the launch began (`mono`).
        public var seconds: Double
        public var launch: String
        public var model: String
        public var promptTokens: Int64
        public var completionTokens: Int64
        public var ms: Int64
        /// Nil when the engine didn't report timings.
        public var decodeTokensPerSecond: Double?
        public var promptTokensPerSecond: Double?
        public var waitedForSlot: Bool
    }

    public let records: [BundleRecord]
    public let generations: [Generation]
    public let tasks: [TaskSummary]
    public let toolCalls: [ToolCall]
    public let warnings: [String]

    public init(records: [BundleRecord]) {
        self.records = records
        generations = records.compactMap { record -> Generation? in
            let e = record.envelope
            guard e.cat == .model, e.event == "generated" else { return nil }
            func number(_ key: String) -> Double? {
                switch e.data[key] {
                case .int(let i): Double(i)
                case .double(let d): d
                default: nil
                }
            }
            func rate(_ tokens: Int64, _ seconds: Double?) -> Double? {
                guard let seconds, seconds > 0 else { return nil }
                return Double(tokens) / seconds
            }
            let completion = e.data["completionTokens"]?.integer ?? 0
            let prompt = e.data["promptTokens"]?.integer ?? 0
            return Generation(
                record: record,
                seconds: Double(e.mono) / 1_000_000_000,
                launch: record.launch,
                model: e["model"] ?? "",
                promptTokens: prompt,
                completionTokens: completion,
                ms: e.data["ms"]?.integer ?? 0,
                decodeTokensPerSecond: rate(completion, number("decodeSeconds")),
                promptTokensPerSecond: rate(prompt, number("promptSeconds")),
                waitedForSlot: e.data["waitedForSlot"] == .bool(true)
            )
        }
        var byTask: [UUID: [BundleRecord]] = [:]
        var taskOrder: [UUID] = []
        for record in records {
            guard let task = record.envelope.task else { continue }
            if byTask[task] == nil { taskOrder.append(task) }
            byTask[task, default: []].append(record)
        }
        tasks = taskOrder.map { task in
            let all = byTask[task] ?? []
            var byRun: [UUID: [BundleRecord]] = [:]
            var runOrder: [UUID] = []
            for record in all {
                guard let run = record.envelope.run else { continue }
                if byRun[run] == nil { runOrder.append(run) }
                byRun[run, default: []].append(record)
            }
            let runs = runOrder.map { run -> RunSummary in
                let items = byRun[run] ?? []
                let start = items.first { $0.envelope.event == "run_started" }?.envelope
                let end = items.last { $0.envelope.event == "run_ended" || $0.envelope.event == "run_threw" }?
                    .envelope
                return RunSummary(
                    id: run,
                    agentName: start?["agentName"] ?? "",
                    model: start?["model"] ?? "",
                    started: start?.ts ?? items.first?.envelope.ts ?? "",
                    cause: end.map { $0["cause"] ?? $0.event },
                    reason: end?["reason"] ?? end?["error"],
                    records: items
                )
            }
            return TaskSummary(id: task, corr: all.first?.envelope.corr ?? "", runs: runs, records: all)
        }

        // Tool calls: each `call` paired with the `result` or `denied` that has its id.
        var calls: [ToolCall] = []
        var position: [String: Int] = [:]
        for record in records where record.envelope.cat == .tools {
            let e = record.envelope
            let key = (e.task?.uuidString ?? "") + "/" + (e["id"] ?? record.id)
            switch e.event {
            case "call", "denied":
                position[key] = calls.count
                calls.append(
                    ToolCall(
                        id: record.id,
                        task: e.task,
                        agent: e.agent,
                        tool: e["tool"] ?? "",
                        outcome: e.event == "denied" ? "denied: " + (e["refusal"] ?? "") : "pending",
                        ms: 0,
                        args: e["args"] ?? "",
                        result: "",
                        ts: e.ts,
                        record: record
                    )
                )
            case "result":
                guard let at = position[key] else { continue }
                calls[at].outcome = e["outcome"] ?? "ok"
                calls[at].ms = e.data["ms"]?.integer ?? 0
                calls[at].result = e["error"] ?? e["preview"] ?? e["bytes"].map { "\($0) bytes" } ?? ""
            default: continue
            }
        }
        toolCalls = calls

        var warnings: [String] = []
        let failed = tasks.flatMap(\.runs).filter { run in
            guard let cause = run.cause else { return false }
            return !["completed", "waiting", "queued", "running", "cancelled"].contains(cause)
        }
        if !failed.isEmpty { warnings.append("\(failed.count) run\(failed.count == 1 ? "" : "s") failed") }
        let threw = records.filter { $0.envelope.event == "run_threw" }.count
        if threw > 0 { warnings.append("\(threw) run\(threw == 1 ? "" : "s") threw") }
        let breaches = records.filter { $0.envelope.event == "budget_breached" }.count
        if breaches > 0 { warnings.append("\(breaches) budget breach\(breaches == 1 ? "" : "es")") }
        let toolFails = calls.filter { $0.outcome == "error" || $0.outcome.hasPrefix("denied") }.count
        if toolFails > 0 {
            warnings.append("\(toolFails) tool call\(toolFails == 1 ? "" : "s") failed or denied")
        }
        let sandboxFails = records.filter {
            $0.envelope.cat == .sandbox && $0.envelope.event.hasSuffix("_failed")
        }
        if !sandboxFails.isEmpty { warnings.append("\(sandboxFails.count) sandbox failure(s)") }
        self.warnings = warnings
    }
}

/// The bundle's `audit.jsonl`, decoded and its hash chain re-checked (spec §6 Audit).
public struct BundleAudit: Sendable {
    public var entries: [AuditEntry]
    public var verification: AuditVerification?
    public var error: String?

    public init(_ data: Data?) {
        guard let data else {
            entries = []
            error = "This bundle has no audit log."
            return
        }
        let decoder = JSONDecoder()
        var entries: [AuditEntry] = []
        var bad = 0
        for line in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
            if let entry = try? decoder.decode(AuditEntry.self, from: Data(line)) {
                entries.append(entry)
            } else {
                bad += 1
            }
        }
        self.entries = entries
        verification = entries.isEmpty ? nil : AuditChain.verify(entries)
        error = bad > 0 ? "\(bad) line\(bad == 1 ? "" : "s") aren't audit entries." : nil
    }
}
