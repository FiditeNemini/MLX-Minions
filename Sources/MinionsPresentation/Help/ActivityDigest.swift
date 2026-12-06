import Foundation
import MinionsCore
import MinionsEngine

/// BUG-07 (Track A): the feedback report's view of what just happened, from the app's own records:
/// the pause switch, the queue, the newest audit errors (by action and code) and the latest
/// benchmark. Content-free like the audit itself: codes and counts, never task text.
public enum ActivityDigest {
    public struct Queue: Sendable, Equatable {
        public var queued: Int
        public var running: Int
        public init(queued: Int, running: Int) {
            self.queued = queued
            self.running = running
        }
    }

    public static func section(
        entries: [AuditEntry],
        pausedSince: Date?,
        paused: Bool,
        queue: Queue,
        bench: BenchReport?,
        now: Date = Date()
    ) -> DiagnosticSection {
        var items: [DiagnosticSection.Item] = []
        let time = Date.FormatStyle(date: .omitted, time: .shortened)
        if paused {
            let since = pausedSince.map { " since \($0.formatted(time))" } ?? ""
            items.append(.init("Agents", "all paused\(since): no task starts until Resume", status: .fail))
        } else {
            items.append(.init("Agents", "running"))
        }
        items.append(
            .init(
                "Queue",
                "\(queue.queued) queued, \(queue.running) running",
                status: paused && queue.queued > 0 ? .warn : .info
            )
        )
        let errors = entries.filter { $0.outcome == .error }
        if errors.isEmpty {
            items.append(.init("Errors", "none in the last \(entries.count) audit entries"))
        } else {
            var counts: [String: Int] = [:]
            var order: [String] = []
            for entry in errors {
                let key = errorKey(entry)
                if counts[key] == nil { order.append(key) }
                counts[key, default: 0] += 1
            }
            for key in order {
                items.append(.init("Error", "\(key) ×\(counts[key] ?? 0)", status: .warn))
            }
        }
        if let bench, let summary = bench.summaries.first {
            let notRun = bench.runs.filter { $0.error != nil }.count
            var line = "\(bench.suite): \(summary.passes)/\(summary.runs) passed"
            if notRun > 0 { line += ", \(notRun) didn't run" }
            items.append(.init("Latest benchmark", line, status: summary.passes < summary.runs ? .warn : .ok))
        }
        return DiagnosticSection(
            id: "audit-activity",
            title: "Recent problems",
            items: items,
            note:
                "the pause switch, the queue, errors in the newest \(entries.count) audit entries, the latest benchmark"
        )
    }

    /// "tool_call search_task_history: not_found", "run_finished: step_limit".
    static func errorKey(_ entry: AuditEntry) -> String {
        let v = entry.detail.values
        var key = entry.action.rawValue
        if case .string(let tool)? = v["tool"] { key += " " + tool }
        if case .string(let code)? = v["reason"] ?? v["error"] { key += ": " + code }
        return key
    }
}
