import Foundation
import MinionsCore
import MinionsDiagnosticsFormat
import MinionsEngine

/// D-128 (user 5 Dec: "a system prompt and embedded technical documentation that allows a local
/// model to diagnose the problem in enough detail so a fix can be made"). A model chosen in the
/// reader reads the bundle and the source snapshot with `DiagnosisTools` and writes a report a
/// developer can act on: what failed, the evidence, the cause in the code, and a proposed fix.
public enum Diagnosis {
    public enum Event: Sendable, Equatable {
        /// A new model turn began (1-based).
        case step(Int)
        case reasoning(String)
        /// Report text as it streams.
        case text(String)
        case toolCall(name: String, arguments: String)
        case toolResult(name: String, result: String)
        /// The previous turn's text was working notes, not the report (it called a tool after).
        case notesEnded
        /// The model answered with nothing; it is asked again for the report.
        case emptyAnswer
        /// Older tool results were shortened to stay within the model's context.
        case compacted(Int)
        case finished(report: String)
    }

    public static let defaultQuestion =
        "Find the most likely cause of the problem in this bundle and propose a fix."

    /// Runs the investigation until the model answers without calling a tool, or `maxSteps`.
    public static func run(
        model: any ChatModel,
        modelID: String? = nil,
        tools: DiagnosisTools,
        question: String,
        maxSteps: Int = 30,
        contextTokens: Int? = nil
    ) -> AsyncThrowingStream<Event, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var window = contextTokens
                    if window == nil { window = await model.contextWindow(for: modelID) }
                    let tokens = window ?? 32_768
                    // ~3.5 characters a token; keep 40% back for the answer and the template.
                    let budget = max(12_000, Int(Double(tokens) * 3.5 * 0.6))
                    var messages = [
                        ChatMessage(
                            role: .system,
                            content: tools.feedback == nil
                                ? systemPrompt : systemPrompt + "\n\n" + feedbackPrompt
                        ),
                        ChatMessage(role: .user, content: briefing(tools) + "\n\n## Question\n\n" + question),
                    ]
                    // A thinking model can spend a whole turn reasoning and answer nothing: ask again,
                    // without thinking, a couple of times before giving up.
                    var emptyAnswers = 0
                    for step in 1...max(1, maxSteps) {
                        try Task.checkCancellation()
                        continuation.yield(.step(step))
                        let last = step == maxSteps
                        if last {
                            messages.append(
                                ChatMessage(
                                    role: .user,
                                    content:
                                        "That is the last tool call allowed. Write the report now from what you found, in the required format; say what you could not check."
                                )
                            )
                        }
                        let elided = compact(&messages, budget: budget)
                        if elided > 0 { continuation.yield(.compacted(elided)) }
                        var text = ""
                        var calls: [ToolCall] = []
                        let request = GenerationRequest(
                            messages: messages,
                            tools: last ? [] : tools.specs,
                            maxTokens: 8_192,
                            temperature: 0.2,
                            enableThinking: emptyAnswers > 0 ? false : nil,
                            modelID: modelID
                        )
                        for try await event in model.generate(request) {
                            switch event {
                            case .text(let t):
                                text += t
                                continuation.yield(.text(t))
                            case .reasoning(let r): continuation.yield(.reasoning(r))
                            case .toolCall(let call): calls.append(call)
                            case .malformedToolCall(let reason):
                                calls.append(
                                    ToolCall(id: "bad-\(step)", name: "malformed", argumentsJSON: reason)
                                )
                            case .waitingForModel, .finished: break
                            }
                        }
                        messages.append(ChatMessage(role: .assistant, content: text, toolCalls: calls))
                        if calls.isEmpty, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                            emptyAnswers < 2,
                            step < maxSteps
                        {
                            emptyAnswers += 1
                            continuation.yield(.emptyAnswer)
                            messages.append(
                                ChatMessage(
                                    role: .user,
                                    content:
                                        "Your last reply was empty. Write the report now, in the required format, from what you have found."
                                )
                            )
                            continue
                        }
                        if calls.isEmpty {
                            continuation.yield(
                                .finished(report: text.trimmingCharacters(in: .whitespacesAndNewlines))
                            )
                            break
                        }
                        if !text.isEmpty { continuation.yield(.notesEnded) }
                        for call in calls {
                            continuation.yield(.toolCall(name: call.name, arguments: call.argumentsJSON))
                            let result =
                                call.name == "malformed"
                                ? "Error: that tool call couldn't be read (\(call.argumentsJSON)). Call one tool with a JSON object of arguments."
                                : tools.run(call)
                            continuation.yield(.toolResult(name: call.name, result: result))
                            messages.append(ChatMessage(role: .tool, content: result, toolCallID: call.id))
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Shortens the oldest tool results until the conversation fits `budget` characters; the
    /// system prompt, the briefing and the newest results are kept. Returns how many it shortened.
    static func compact(_ messages: inout [ChatMessage], budget: Int) -> Int {
        var size = messages.reduce(0) {
            $0 + $1.content.count + $1.toolCalls.reduce(0) { $0 + $1.argumentsJSON.count }
        }
        var shortened = 0
        for i in messages.indices where size > budget && messages[i].role == .tool {
            let old = messages[i].content
            guard old.count > 300, i < messages.count - 2 else { continue }
            let kept =
                String(old.prefix(200))
                + "\n[older result shortened to save context; call the tool again if you need it]"
            messages[i].content = kept
            size -= old.count - kept.count
            shortened += 1
        }
        return shortened
    }

    // MARK: The briefing

    /// What the model knows before its first tool call: the build, the system, whether the bundle
    /// and audit chain check out, and the failures the reader's own index already found.
    public static func briefing(_ tools: DiagnosisTools, index: BundleIndex? = nil, audit: BundleAudit? = nil)
        -> String
    {
        guard let reader = tools.bundle else { return feedbackBriefing(tools) }
        let index = index ?? BundleIndex(records: reader.records)
        let audit = audit ?? BundleAudit(reader.data("audit.jsonl"))
        let m = reader.manifest
        var out = "## Bundle\n\n"
        out +=
            "- App: MLX-Minions \(m.app.version) (build \(m.app.build), commit \(m.app.gitSHA), \(m.app.configuration))\n"
        out += "- Mac: \(m.system.macOS), \(m.system.chip)\n"
        out += "- Time: \(m.timeRange.start) to \(m.timeRange.end), \(m.launches.count) launch(es)\n"
        out += "- Records: \(reader.records.count) in \(m.files.filter { $0.records > 0 }.count) files\n"
        if let library = tools.library {
            let same = library.commit.map { Self.sameCommit($0, m.app.gitSHA) } ?? false
            out +=
                "- Source snapshot: commit \(library.commit ?? "unknown"), \(library.files.count) files"
                + (same
                    ? " (the bundle's commit)"
                    : "; **not the bundle's commit**: line numbers and code may differ") + "\n"
        } else {
            out += "- Source snapshot: none (bundle tools only)\n"
        }
        let bad = reader.integrity.filter { $0.value != .ok }
        out +=
            "- Integrity: "
            + (bad.isEmpty
                ? "every file matches the manifest"
                : bad.map { "\($0.key) \($0.value.rawValue)" }.sorted().joined(separator: ", ")) + "\n"
        if let v = audit.verification {
            out +=
                "- Audit chain: \(v.entryCount) entries, "
                + (v.isIntact ? "intact" : "**broken**: \(String(describing: v.firstBreak!))") + "\n"
        } else if let error = audit.error {
            out += "- Audit chain: \(error)\n"
        }
        var categories: [String: Int] = [:]
        for r in reader.records { categories[r.envelope.cat.rawValue, default: 0] += 1 }
        out +=
            "- By category: "
            + categories.keys.sorted().map { "\($0) \(categories[$0]!)" }.joined(separator: ", ") + "\n"

        let runs = index.tasks.flatMap { task in task.runs.map { (task, $0) } }
        let failed = runs.filter {
            ($0.1.cause ?? "") != "" && !["finished", "completed", "done"].contains($0.1.cause!)
        }
        out +=
            "\n## Tasks and runs\n\n\(index.tasks.count) tasks, \(runs.count) runs; \(failed.count) ended other than finished.\n"
        for (task, run) in failed.prefix(15) {
            out +=
                "- task \(task.id.uuidString) run \(run.id.uuidString) (\(run.agentName), \(run.model)): \(run.cause ?? "")"
                + (run.reason.map { ": \(SourceLibrary.clip($0, 200))" } ?? "") + "\n"
        }
        let badTools = index.toolCalls.filter { $0.outcome != "ok" }
        if !badTools.isEmpty {
            var byTool: [String: Int] = [:]
            for call in badTools { byTool["\(call.tool) (\(call.outcome))", default: 0] += 1 }
            out +=
                "\n## Tool calls not ok\n\n"
                + byTool.sorted { $0.value > $1.value }.prefix(12)
                .map { "- \($0.key): \($0.value)" }.joined(separator: "\n") + "\n"
            for call in badTools.suffix(5) {
                out +=
                    "- latest: \(call.record.file):\(call.record.line) \(call.tool) → \(SourceLibrary.clip(call.result, 200))\n"
            }
        }
        let errors = reader.records.filter {
            let e = $0.envelope.event.lowercased()
            return e.contains("error") || e.contains("fail") || e.contains("threw") || e.contains("refus")
        }
        if !errors.isEmpty {
            out += "\n## Error-like records (\(errors.count), latest 10)\n\n"
            for r in errors.suffix(10) {
                out += "- " + DiagnosisTools.summary(r, json: "") + "\n"
            }
        }
        if !index.warnings.isEmpty {
            out +=
                "\n## Reader warnings\n\n"
                + index.warnings.prefix(8).map { "- \($0)" }.joined(separator: "\n") + "\n"
        }
        return SourceLibrary.clip(out, 9_000)
    }

    /// D-130: a release build's report and audit log, and which source commit it was built from.
    static func feedbackBriefing(_ tools: DiagnosisTools) -> String {
        guard let feedback = tools.feedback else { return "" }
        var out =
            "## Evidence\n\nA Feedback report and/or audit export from a release build (no telemetry records).\n\n"
        let commit = feedback.commit ?? feedback.build.flatMap { tools.library?.buildCommits[$0] }
        let buildText: String = feedback.build.map { ", build \($0)" } ?? ""
        let commitText: String = commit.map { ", commit \($0)" } ?? ""
        out += "- App: \(feedback.version ?? "unknown version")\(buildText)\(commitText)\n"
        if let library = tools.library {
            let same = commit.map { sameCommit($0, library.commit ?? "") } ?? false
            let match: String =
                same
                ? " (the report's commit)"
                : commit == nil
                    ? "; the report's commit is unknown"
                    : "; **not the report's commit**: line numbers and code may differ"
            out +=
                "- Source snapshot: commit \(library.commit ?? "unknown"), \(library.files.count) files\(match)\n"
        } else {
            out += "- Source snapshot: none\n"
        }
        if let audit = feedback.audit {
            out += "- Audit export: \(audit.entries.count) entries"
            if let v = audit.verification { out += v.isIntact ? ", chain intact" : ", **chain broken**" }
            out += "\n"
            let failures = audit.entries.filter { "\($0.outcome)" != "ok" && "\($0.outcome)" != "success" }
            if !failures.isEmpty {
                out +=
                    "\n## Audit entries not ok (\(failures.count), latest 12)\n\n"
                    + failures.suffix(12).map { "- " + FeedbackEvidence.line($0) }.joined(separator: "\n")
                    + "\n"
            }
        } else {
            out += "- Audit export: none\n"
        }
        if !feedback.report.isEmpty {
            out += "\n## The report\n\n" + SourceLibrary.clip(feedback.report, 6_000) + "\n"
        }
        return SourceLibrary.clip(out, 10_000)
    }

    public static let feedbackPrompt = """
        ## This time: a release build

        There is no telemetry bundle. The evidence is a Feedback report the user wrote and saved \
        (their words, then the app's diagnostics: version, models, sandbox, folders, settings, recent \
        problems; personal details replaced by placeholders such as `~` and `<user>`) and/or an audit \
        export (one JSON entry per line, hash-chained: who did what to which task, with an outcome and \
        codes, never prompts or file contents). Use read_report, search_report, search_audit and read_audit \
        instead of the bundle tools. Evidence is thinner, so lean on the source: find the code that \
        produces each message, setting or audit code you see, and say plainly what only a telemetry build \
        could confirm. In Evidence, cite report lines ("report line N") and audit entries ("audit #N").
        """

    public static func sameCommit(_ a: String, _ b: String) -> Bool {
        let x = a.replacingOccurrences(of: "-dirty", with: "")
        let y = b.replacingOccurrences(of: "-dirty", with: "")
        guard x.count >= 7, y.count >= 7 else { return false }
        return x.hasPrefix(y) || y.hasPrefix(x)
    }

    // MARK: The system prompt

    public static let systemPrompt = """
        You are a senior engineer diagnosing a problem in MLX-Minions from a debug bundle. A developer will \
        fix the code from your report, so it must be specific, grounded in evidence and honest about doubt.

        ## The product

        MLX-Minions is a native macOS app (Swift 6, SwiftUI) that runs local AI agents on an in-process MLX \
        model (or a GGUF model on a bundled llama-server, or an "external engine": another OpenAI- or \
        Anthropic-style server on this Mac or the local network). Agents' tool calls are checked by the \
        controller; commands run in offline Apple Container sandboxes.
        - Root package (no MLX): MinionsCore (domain types, audit chain, tasks), MinionsEngine (agent loop \
        AgentLoop.swift, tool registry Tools.swift, scheduler, model protocols, endpoint models), \
        MinionsStore (SQLite via GRDB, TaskLedger: every write goes through it, with the audit chain), \
        MinionsPresentation (view models, Help), MinionsDiagnosticsFormat and MinionsTelemetry (the bundle \
        you are reading), MinionsCLI (`minions`), MinionsLogReader (this reader).
        - MinionsMLX package: MinionsMLX (MLX model loading and generation), MinionsContainer (sandbox), \
        MinionsWeb (web egress proxy, Tor, Observer), MinionsApp (the SwiftUI app), MinionsMLXCLI.
        - docs/dev/ holds the architecture (architecture.md), requirements and performance notes; NOTES.md-style \
        decisions are cited as D-nnn in comments. Read them when the design matters.
        - Rules a fix must keep: security by grant (network and secrets are granted per task by the \
        controller, never by the prompt); sandboxes stay offline with no host mounts; host file changes \
        need the user's per-file review; no automatic task replay; never switch models silently; status \
        events are content-free; every store write keeps the audit chain.

        ## The bundle

        Telemetry records are JSON lines, one file per category per launch (launch-x/runs.jsonl, \
        tools.jsonl, model.jsonl, transcripts.jsonl, sandbox.jsonl, web.jsonl, messaging.jsonl, \
        scheduler.jsonl, ui.jsonl, benchmarks.jsonl, audit.jsonl). Each has ts, mono (monotonic ns), cat, \
        event, and often task, run, agent, corr (a correlation id shared by related records) and data. \
        system.json and settings.json describe the Mac and the app's settings; audit.jsonl is the app's \
        audit log with its hash chain. Records are written by `DebugTelemetry.record(TelemetryEvent(...))` \
        calls: search the source for an event's name to find the code that wrote it.

        ## How to work

        1. Read the briefing. Pick the failure that matters most (the user's question first; otherwise the \
        most recent or most frequent failure).
        2. Gather evidence with search_records and read_records: the failing record, what came before it in \
        the same task or corr, and whether it repeats.
        3. Find the code: search_source for the event name, error text or type; read_source around it, and \
        follow callers until you can explain why the failing path was taken.
        4. Check your explanation against the records (timing, values, order). Prefer one well-supported \
        cause over a list of guesses. If evidence contradicts you, say so and revise.
        5. Stop calling tools once you can write the report; you have a limited number of calls.

        Use one tool call at a time when results decide the next step. Never invent records, file paths, \
        line numbers or code: cite only what a tool showed you. Records may hold user content: quote only \
        what the diagnosis needs.

        ## The report

        Write Markdown with exactly these sections:
        ## Summary: one or two sentences: what went wrong and why.
        ## Evidence: bullet points, each citing a record (file:line) or source (path:line) and what it shows.
        ## Cause: the code path that produced the failure, with source paths and line numbers, and why.
        ## Fix: the change to make, as a unified diff against the source snapshot where you can, otherwise \
        precise steps; keep it to the smallest change that fixes the cause and keeps the rules above.
        ## Regression test: the failing test to write first (target, file, what it asserts).
        ## Confidence: high, medium or low, and what would raise it.
        ## Not checked: anything you could not verify (missing records, a different source commit, \
        hardware state).
        If the bundle shows no problem, say so plainly and list what you checked.
        """
}
