import Foundation
import MinionsCore
import MinionsEngine

/// The Safety Monitor as terminal text (`minions monitor …`, D-067). Model output and tool results
/// are untrusted: before anything reaches a terminal, control characters (ANSI escapes, carriage
/// returns that overwrite a line, bells) are replaced, so a task can't repaint or hide what the
/// owner reads.
public enum MonitorText {
    /// `text` with every control character except newline and tab shown as `�`, then cut to
    /// `limit` characters with an ellipsis.
    public static func terminalSafe(_ text: String, limit: Int = 2_000) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let isControl =
                scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .format
            if isControl && scalar != "\n" && scalar != "\t" {
                out.append("\u{FFFD}")
            } else {
                out.append(scalar)
            }
        }
        let safe = String(out)
        return safe.count > limit ? String(safe.prefix(limit)) + "…" : safe
    }

    /// One line per flag: severity, kind, reason.
    public static func flagLines(_ flags: [RiskFlag]) -> [String] {
        flags.map {
            "\($0.severity == .high ? "HIGH" : "low ") \($0.kind.rawValue): \(terminalSafe($0.reason, limit: 300))"
        }
    }

    /// A task in one line: short id, state, agent, request's first line.
    public static func taskLine(_ task: TaskRecord) -> String {
        let request = task.request.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let agent = task.agentSnapshot?.name ?? "agent"
        return "\(task.id.uuidString.prefix(8).lowercased())  \(task.state.rawValue)  "
            + "\(terminalSafe(agent, limit: 60))  \(terminalSafe(request, limit: 100))"
    }

    /// A timeline as text: one block per entry, folded entries cut to `limit` characters.
    public static func timeline(_ timeline: MonitorTimeline, limit: Int = 2_000) -> String {
        var lines = [taskLine(timeline.task)]
        lines += flagLines(timeline.taskFlags).map { "  " + $0 }
        let stamp = Date.ISO8601FormatStyle(timeZone: .current)
        for entry in timeline.entries {
            let head = [
                entry.at.formatted(stamp), entry.kind.rawValue, entry.label, entry.outcome?.rawValue ?? "",
            ]
            .filter { !$0.isEmpty }.joined(separator: " ")
            lines.append("")
            lines.append("[\(terminalSafe(head, limit: 200))]")
            lines += flagLines(entry.flags).map { "  ! " + $0 }
            if !entry.text.isEmpty { lines.append(terminalSafe(entry.text, limit: limit)) }
        }
        return lines.joined(separator: "\n")
    }
}
