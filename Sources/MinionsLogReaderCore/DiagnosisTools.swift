import Foundation
import MinionsCore
import MinionsDiagnosticsFormat

/// D-128: what the diagnosing model may do. Every tool only reads: the opened bundle (already
/// checked and unzipped by `DebugBundleReader`) and the source snapshot. Arguments come from the
/// model, so each is decoded, checked and capped here; a bad call is a readable failure, not a throw.
public struct DiagnosisTools: Sendable {
    /// The evidence: a telemetry bundle (debug builds) or a Feedback report / audit export (D-130).
    public let bundle: DebugBundleReader?
    public let feedback: FeedbackEvidence?
    public let library: SourceLibrary?
    /// Most characters one tool result may hand back.
    public static let resultLimit = 7_000

    public init(bundle: DebugBundleReader, library: SourceLibrary?) {
        self.bundle = bundle
        self.feedback = nil
        self.library = library
    }

    public init(feedback: FeedbackEvidence, library: SourceLibrary?) {
        self.bundle = nil
        self.feedback = feedback
        self.library = library
    }

    public var specs: [ToolSpec] {
        var specs =
            feedback != nil
            ? feedbackSpecs
            : [
                spec(
                    "search_records",
                    "Find telemetry records in the bundle. Every filter is optional; give at least one. Returns one line per record: file:line, time, category, event, task, and its data, shortened.",
                    [
                        "text": (
                            "string", "Case-insensitive text anywhere in the record (event, data, ids)."
                        ),
                        "category": (
                            "string",
                            "One of: scheduler, runs, tools, model, transcripts, benchmarks, sandbox, web, messaging, ui, audit, oslog.",
                        ),
                        "task": ("string", "A task id (UUID); only that task's records."),
                        "limit": ("integer", "Most records to return (default 40, at most 100)."),
                    ],
                    required: []
                ),
                spec(
                    "read_records",
                    "Read whole records around one record, as JSON, in file order: the record at file:line and the ones before and after it.",
                    [
                        "file": (
                            "string",
                            "The record's file, as search_records shows it (for example launch-a/runs.jsonl)."
                        ),
                        "line": ("integer", "The record's line."),
                        "before": ("integer", "Records before it (default 3, at most 20)."),
                        "after": ("integer", "Records after it (default 3, at most 20)."),
                    ],
                    required: ["file", "line"]
                ),
                spec(
                    "read_bundle_file",
                    "Read one of the bundle's other files (system.json, settings.json, audit.jsonl, README.txt, manifest.json), from a character offset.",
                    [
                        "path": ("string", "The file's path in the bundle."),
                        "offset": ("integer", "Character to start at (default 0)."),
                    ],
                    required: ["path"]
                ),
            ]
        if library != nil {
            specs += [
                spec(
                    "search_source",
                    "Search MLX-Minions' source code, tests, scripts and developer docs (case-insensitive text, not a regex). Returns path:line: text. Search for an event name, an error message or a type to find where it comes from.",
                    [
                        "text": ("string", "The text to find."),
                        "path_prefix": (
                            "string", "Only under this folder (for example Sources/MinionsEngine)."
                        ),
                    ],
                    required: ["text"]
                ),
                spec(
                    "read_source",
                    "Read a source or doc file with line numbers.",
                    [
                        "path": ("string", "The file's path, as search_source or list_source shows it."),
                        "start_line": ("integer", "First line (default 1)."),
                        "line_count": ("integer", "How many lines (default 150, at most 300)."),
                    ],
                    required: ["path"]
                ),
                spec(
                    "list_source",
                    "List the files under a folder of the source snapshot.",
                    ["path_prefix": ("string", "The folder, or empty for the top-level layout.")],
                    required: []
                ),
            ]
        }
        return specs
    }

    /// Runs one call; the text goes back to the model.
    public func run(_ call: ToolCall) -> String {
        guard let data = call.argumentsJSON.data(using: .utf8), data.count <= 8_192,
            let args = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return "Error: the arguments must be a JSON object." }
        let result: String
        switch call.name {
        case "read_report": result = readReport(args)
        case "search_report": result = searchReport(args)
        case "search_audit": result = searchAudit(args)
        case "read_audit": result = readAudit(args)
        case "search_records": result = searchRecords(args)
        case "read_records": result = readRecords(args)
        case "read_bundle_file": result = readBundleFile(args)
        case "search_source": result = searchSource(args)
        case "read_source": result = readSource(args)
        case "list_source": result = listSource(args)
        default: result = "Error: there is no tool \"\(call.name)\"."
        }
        return SourceLibrary.clip(result, Self.resultLimit)
    }

    // MARK: Bundle

    func searchRecords(_ args: [String: Any]) -> String {
        guard let bundle else {
            return "Error: there is no telemetry bundle; use the report and audit tools."
        }
        let text = (args["text"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        let category = (args["category"] as? String)?.lowercased() ?? ""
        let task = (args["task"] as? String).flatMap {
            UUID(uuidString: $0.trimmingCharacters(in: .whitespaces))
        }
        if !category.isEmpty, TelemetryCategory(rawValue: category) == nil {
            return "Error: unknown category \"\(category)\"."
        }
        if args["task"] != nil, task == nil { return "Error: task must be a UUID." }
        guard !text.isEmpty || !category.isEmpty || task != nil else {
            return "Error: give text, category or task."
        }
        let limit = Self.int(args["limit"], default: 40, max: 100)
        var lines: [String] = []
        var total = 0
        for record in bundle.records {
            let e = record.envelope
            if !category.isEmpty, e.cat.rawValue != category { continue }
            if let task, e.task != task { continue }
            let json = Self.json(e)
            if !text.isEmpty, json.range(of: text, options: .caseInsensitive) == nil { continue }
            total += 1
            if lines.count < limit { lines.append(Self.summary(record, json: json)) }
        }
        if total == 0 { return "No records match." }
        return
            "\(total) record\(total == 1 ? "" : "s") match\(total > lines.count ? ", first \(lines.count)" : ""):\n"
            + lines.joined(separator: "\n")
    }

    func readRecords(_ args: [String: Any]) -> String {
        guard let bundle else {
            return "Error: there is no telemetry bundle; use the report and audit tools."
        }
        guard let file = args["file"] as? String, let line = Self.optionalInt(args["line"]) else {
            return "Error: give file and line."
        }
        let inFile = bundle.records.filter { $0.file == file }.sorted { $0.line < $1.line }
        guard let at = inFile.firstIndex(where: { $0.line == line }) else {
            return "Error: no record at \(file):\(line)."
        }
        let before = Self.int(args["before"], default: 3, max: 20)
        let after = Self.int(args["after"], default: 3, max: 20)
        let slice = inFile[max(0, at - before)...min(inFile.count - 1, at + after)]
        return slice.map {
            "\($0.file):\($0.line)\($0.line == line ? "  <<" : "")\n"
                + SourceLibrary.clip(Self.json($0.envelope), 2_500)
        }
        .joined(separator: "\n")
    }

    func readBundleFile(_ args: [String: Any]) -> String {
        guard let bundle else {
            return "Error: there is no telemetry bundle; use the report and audit tools."
        }
        guard let path = args["path"] as? String, BundlePath.isSafe(path), let data = bundle.data(path) else {
            let names = (bundle.otherFiles + ["manifest.json"]).sorted().joined(separator: ", ")
            return "Error: no such file. The bundle's other files: \(names)."
        }
        let text = String(decoding: data, as: UTF8.self)
        let offset = min(Self.int(args["offset"], default: 0, max: .max), text.count)
        let start = text.index(text.startIndex, offsetBy: offset)
        let part = String(text[start...].prefix(Self.resultLimit - 200))
        let end = offset + part.count
        return
            "\(path), characters \(offset)-\(end) of \(text.count)\(end < text.count ? " (more: offset \(end))" : ""):\n"
            + part
    }

    // MARK: Feedback report and audit export (D-130)

    var feedbackSpecs: [ToolSpec] {
        var specs = [
            spec(
                "read_report",
                "Read the Feedback report (Markdown: the user's words and the app's diagnostics, redacted), from a character offset.",
                ["offset": ("integer", "Character to start at (default 0).")],
                required: []
            ),
            spec(
                "search_report",
                "Find lines of the Feedback report containing text (case-insensitive).",
                ["text": ("string", "The text to find.")],
                required: ["text"]
            ),
        ]
        if feedback?.audit != nil {
            specs += [
                spec(
                    "search_audit",
                    "Find audit log entries (oldest first) containing text in their actor, action, outcome, task or detail. Returns one line per entry: #sequence, time, actor, action, outcome, task, detail.",
                    [
                        "text": ("string", "Case-insensitive text; empty lists the latest entries."),
                        "limit": ("integer", "Most entries (default 40, at most 100)."),
                    ],
                    required: []
                ),
                spec(
                    "read_audit",
                    "Read audit entries around one sequence number, in full.",
                    [
                        "sequence": ("integer", "The entry's #sequence."),
                        "before": ("integer", "Entries before it (default 3, at most 20)."),
                        "after": ("integer", "Entries after it (default 3, at most 20)."),
                    ],
                    required: ["sequence"]
                ),
            ]
        }
        return specs
    }

    func readReport(_ args: [String: Any]) -> String {
        guard let report = feedback?.report, !report.isEmpty else {
            return "Error: no Feedback report was opened."
        }
        let offset = min(Self.int(args["offset"], default: 0, max: .max), report.count)
        let part = String(
            report[report.index(report.startIndex, offsetBy: offset)...].prefix(Self.resultLimit - 200)
        )
        let end = offset + part.count
        return
            "Report, characters \(offset)-\(end) of \(report.count)\(end < report.count ? " (more: offset \(end))" : ""):\n"
            + part
    }

    func searchReport(_ args: [String: Any]) -> String {
        guard let report = feedback?.report, !report.isEmpty else {
            return "Error: no Feedback report was opened."
        }
        guard let text = args["text"] as? String, !text.trimmingCharacters(in: .whitespaces).isEmpty else {
            return "Error: give text."
        }
        let hits = report.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            .filter { $0.element.range(of: text, options: .caseInsensitive) != nil }
        if hits.isEmpty { return "No report lines contain \"\(text)\"." }
        return hits.prefix(60).map { "line \($0.offset + 1): \(SourceLibrary.clip(String($0.element), 300))" }
            .joined(separator: "\n")
    }

    func searchAudit(_ args: [String: Any]) -> String {
        guard let entries = feedback?.audit?.entries, !entries.isEmpty else {
            return "Error: no audit export was opened."
        }
        let text = (args["text"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        let limit = Self.int(args["limit"], default: 40, max: 100)
        let lines = entries.map(FeedbackEvidence.line)
        let matching =
            text.isEmpty ? lines : lines.filter { $0.range(of: text, options: .caseInsensitive) != nil }
        if matching.isEmpty { return "No audit entries match." }
        let shown = text.isEmpty ? Array(matching.suffix(limit)) : Array(matching.prefix(limit))
        return
            "\(matching.count) entr\(matching.count == 1 ? "y" : "ies")\(matching.count > shown.count ? ", showing \(shown.count)" : ""):\n"
            + shown.joined(separator: "\n")
    }

    func readAudit(_ args: [String: Any]) -> String {
        guard let entries = feedback?.audit?.entries, !entries.isEmpty else {
            return "Error: no audit export was opened."
        }
        guard let sequence = Self.optionalInt(args["sequence"]),
            let at = entries.firstIndex(where: { $0.sequence == Int64(sequence) })
        else { return "Error: no audit entry with that sequence." }
        let before = Self.int(args["before"], default: 3, max: 20)
        let after = Self.int(args["after"], default: 3, max: 20)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return entries[max(0, at - before)...min(entries.count - 1, at + after)].map { entry in
            let json = (try? encoder.encode(entry)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            return "#\(entry.sequence)\(entry.sequence == Int64(sequence) ? "  <<" : "")\n"
                + SourceLibrary.clip(json, 2_000)
        }.joined(separator: "\n")
    }

    // MARK: Source

    func searchSource(_ args: [String: Any]) -> String {
        guard let library else { return "Error: no source snapshot." }
        guard let text = args["text"] as? String, !text.trimmingCharacters(in: .whitespaces).isEmpty else {
            return "Error: give text."
        }
        let found = library.search(text, under: args["path_prefix"] as? String ?? "")
        if found.total == 0 { return "No lines contain \"\(text)\"." }
        return
            "\(found.total) line\(found.total == 1 ? "" : "s")\(found.total > found.hits.count ? ", first \(found.hits.count)" : ""):\n"
            + found.hits.map { "\($0.path):\($0.line): \($0.text)" }.joined(separator: "\n")
    }

    func readSource(_ args: [String: Any]) -> String {
        guard let library else { return "Error: no source snapshot." }
        guard let path = args["path"] as? String else { return "Error: give path." }
        do {
            return try library.read(
                path,
                from: Self.int(args["start_line"], default: 1, max: .max),
                count: Self.int(args["line_count"], default: 150, max: 300)
            )
        } catch {
            let near = library.files.filter { $0.hasSuffix("/" + (path as NSString).lastPathComponent) }
                .prefix(5)
            return "Error: \(error.localizedDescription)"
                + (near.isEmpty ? "" : " Did you mean: \(near.joined(separator: ", "))?")
        }
    }

    func listSource(_ args: [String: Any]) -> String {
        guard let library else { return "Error: no source snapshot." }
        let prefix = args["path_prefix"] as? String ?? ""
        if SourceLibrary.clean(prefix).isEmpty {
            // The layout: each top-level folder (two levels for the source trees) with its file count.
            var counts: [String: Int] = [:]
            for path in library.files {
                let parts = path.split(separator: "/")
                let depth = ["Sources", "Tests", "MinionsMLX"].contains(String(parts[0])) ? 2 : 1
                counts[
                    parts.prefix(min(depth, parts.count - 1)).joined(separator: "/").ifEmpty(path),
                    default: 0
                ] += 1
            }
            return counts.keys.sorted().map { "\($0) (\(counts[$0]!) files)" }.joined(separator: "\n")
        }
        let listed = library.list(prefix)
        if listed.total == 0 { return "Nothing under \"\(prefix)\"." }
        return listed.paths.joined(separator: "\n")
            + (listed.total > listed.paths.count ? "\n… \(listed.total - listed.paths.count) more" : "")
    }

    // MARK: Helpers

    static func json(_ envelope: TelemetryEnvelope) -> String {
        (try? envelope.jsonLine()) ?? "{}"
    }

    static func summary(_ record: BundleRecord, json: String) -> String {
        let e = record.envelope
        let data =
            e.data.isEmpty
            ? ""
            : " "
                + SourceLibrary.clip(
                    e.data.keys.sorted().map { "\($0)=\(e.data[$0]!.text)" }.joined(separator: " "),
                    300
                )
        return "\(record.file):\(record.line) \(e.ts) \(e.cat.rawValue)/\(e.event)"
            + (e.task.map { " task=\($0.uuidString)" } ?? "") + data
    }

    static func optionalInt(_ value: Any?) -> Int? {
        switch value {
        case let n as Int: n
        case let n as Double where n.isFinite: Int(n)
        case let s as String: Int(s)
        default: nil
        }
    }

    static func int(_ value: Any?, default fallback: Int, max upper: Int) -> Int {
        Swift.max(0, Swift.min(optionalInt(value) ?? fallback, upper))
    }

    func spec(
        _ name: String,
        _ description: String,
        _ properties: [String: (String, String)],
        required: [String]
    )
        -> ToolSpec
    {
        let props = properties.mapValues { ["type": $0.0, "description": $0.1] }
        let schema: [String: Any] = ["type": "object", "properties": props, "required": required]
        let json = (try? JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys])).map {
            String(decoding: $0, as: UTF8.self)
        }
        return ToolSpec(
            name: name,
            description: description,
            parametersJSONSchema: json ?? "{}",
            requires: nil
        )
    }
}

extension String {
    fileprivate func ifEmpty(_ other: String) -> String { isEmpty ? other : self }
}
