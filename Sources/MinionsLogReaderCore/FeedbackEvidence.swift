import Foundation
import MinionsCore

/// D-130 (user 5 Dec: diagnose production builds too). A release build records no telemetry, so
/// what a tester can send is a Help & Feedback report (Markdown, redacted on their Mac) and,
/// optionally, the Audit page's export (JSON lines, hash-chained, content-free). The reader opens
/// either or both and diagnoses from them with the same source tools.
public struct FeedbackEvidence: Sendable {
    public enum OpenError: Error, LocalizedError, Equatable {
        case tooLarge(String)
        case notAReport(String)
        case nothing

        public var errorDescription: String? {
            switch self {
            case .tooLarge(let name):
                "\(name) is larger than the reader opens (8 MB for a report, 256 MB for an audit log)."
            case .notAReport(let name): "\(name) isn't an MLX-Minions Feedback report or audit export."
            case .nothing: "Choose a Feedback report (.md) or an audit export (.jsonl)."
            }
        }
    }

    public static let maxReportBytes = 8 * 1024 * 1024
    public static let maxAuditBytes = 256 * 1024 * 1024

    /// What the reader shows as the title.
    public let name: String
    /// The report's Markdown; empty when only an audit export was opened.
    public let report: String
    public let audit: BundleAudit?
    /// From the report's "**Version**: 0.1.6 (313, 4e869dc)" line, when present.
    public let version: String?
    public let build: String?
    public let commit: String?

    public init(name: String, report: String, audit: BundleAudit?) {
        self.name = name
        self.report = report
        self.audit = audit
        let parsed = Self.parseVersion(report)
        version = parsed.version
        build = parsed.build
        commit = parsed.commit
    }

    /// Opens a report, an audit export, or one of each (in either order).
    public static func open(_ urls: [URL]) throws -> FeedbackEvidence {
        var report: (String, String)?
        var audit: (String, BundleAudit)?
        for url in urls {
            let name = url.lastPathComponent
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if url.pathExtension.lowercased() == "jsonl" {
                guard size <= maxAuditBytes else { throw OpenError.tooLarge(name) }
                let parsed = BundleAudit(try Data(contentsOf: url))
                guard !parsed.entries.isEmpty else { throw OpenError.notAReport(name) }
                audit = (name, parsed)
            } else {
                guard size <= maxReportBytes else { throw OpenError.tooLarge(name) }
                let text = try String(contentsOf: url, encoding: .utf8)
                guard isReport(text) else { throw OpenError.notAReport(name) }
                report = (name, text)
            }
        }
        guard report != nil || audit != nil else { throw OpenError.nothing }
        let name = [report?.0, audit?.0].compactMap { $0 }.joined(separator: " + ")
        return FeedbackEvidence(name: name, report: report?.1 ?? "", audit: audit?.1)
    }

    /// A Feedback report starts "# <product> feedback — <kind>".
    public static func isReport(_ text: String) -> Bool {
        let first = text.prefix(300).split(separator: "\n").first.map(String.init) ?? ""
        return first.hasPrefix("# ") && first.localizedCaseInsensitiveContains(" feedback")
    }

    /// "0.1.6 (313)", "0.1.6 (313, 4e869dc)" or "0.1.0 (8755168-dirty)".
    static func parseVersion(_ report: String) -> (version: String?, build: String?, commit: String?) {
        guard let line = report.split(separator: "\n").first(where: { $0.contains("**Version**:") }) else {
            return (nil, nil, nil)
        }
        let value =
            line.components(separatedBy: "**Version**:").last?.trimmingCharacters(in: .whitespaces) ?? ""
        let version = value.split(separator: " ").first.map(String.init)
        var build: String?
        var commit: String?
        if let open = value.firstIndex(of: "("), let close = value.lastIndex(of: ")"), open < close {
            for part in value[value.index(after: open)..<close].split(separator: ",") {
                let p = part.trimmingCharacters(in: .whitespaces)
                if !p.isEmpty, p.allSatisfy(\.isNumber) { build = p } else if p.count >= 7 { commit = p }
            }
        }
        return (version, build, commit)
    }

    /// One line per audit entry, for search and reading.
    static func line(_ entry: AuditEntry) -> String {
        let time = Date(timeIntervalSince1970: Double(entry.timestampMs) / 1000).ISO8601Format()
        let detail =
            (try? JSONEncoder().encode(entry.detail)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return "#\(entry.sequence) \(time) \(entry.actor) \(entry.action) \(entry.outcome)"
            + (entry.taskID.map { " task=\($0.uuidString)" } ?? "") + " " + SourceLibrary.clip(detail, 400)
    }
}
