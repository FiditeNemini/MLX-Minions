import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import SwiftUI

/// RT-004: the benchmark suites in the app, on the default model (the same runner as
/// `minions-mlx bench`). Reports are kept as JSON in the data folder (backups include them).
extension AppModel {
    static var benchmarksFolder: URL {
        MinionsStores.defaultDirectory().appendingPathComponent("benchmarks", isDirectory: true)
    }

    struct SavedBench: Identifiable, Hashable {
        var id: URL { url }
        var url: URL
        var date: Date
        var report: BenchReport

        static func == (a: SavedBench, b: SavedBench) -> Bool { a.url == b.url }
        func hash(into h: inout Hasher) { h.combine(url) }
    }

    func savedBenchmarks() -> [SavedBench] {
        let fm = FileManager.default
        let urls =
            (try? fm.contentsOfDirectory(
                at: Self.benchmarksFolder,
                includingPropertiesForKeys: [.creationDateKey]
            )) ?? []
        return urls.filter { $0.pathExtension == "json" }.compactMap { url in
            guard let data = try? Data(contentsOf: url),
                let report = try? JSONDecoder().decode(BenchReport.self, from: data)
            else { return nil }
            let date = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return SavedBench(url: url, date: date, report: report)
        }.sorted { $0.date > $1.date }
    }

    /// Runs `suite` on the default model; reports each case as it finishes.
    func runBenchmark(
        suite: String,
        repeats: Int,
        started: @escaping @Sendable (String, Int, Int) -> Void = { _, _, _ in },
        progress: @escaping @Sendable (CaseRun) -> Void
    ) async throws -> BenchReport {
        let runner = BenchRunner(
            configs: [BenchConfig(label: "app", model: engine.backend.model)],
            suite: suite,
            repeats: repeats,
            stores: { try MinionsStores.inMemory() },
            sandbox: engine.backend.sandbox
        )
        // Track A (BUG-06): a benchmark run is audited, counts and failure codes only.
        _ = try? await engine.stores.audit.append(
            AuditDraft(
                actor: .user,
                action: .benchRunStarted,
                detail: try AuditDetail(["suite": .string(suite), "repeats": .int(Int64(repeats))])
            )
        )
        let report: BenchReport
        do {
            report = try await runner.run(progress: { run, _ in progress(run) }, started: started)
        } catch {
            _ = try? await engine.stores.audit.append(
                AuditDraft(
                    actor: .system,
                    action: .benchRunFinished,
                    outcome: .error,
                    detail: try AuditDetail([
                        "suite": .string(suite),
                        "reason": .string(error is CancellationError ? "cancelled" : "error"),
                    ])
                )
            )
            throw error
        }
        _ = try? await engine.stores.audit.append(
            AuditDraft(
                actor: .system,
                action: .benchRunFinished,
                outcome: report.runs.allSatisfy(\.pass) ? .ok : .error,
                detail: try BenchReport.auditDetail(report)
            )
        )
        let folder = Self.benchmarksFolder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(report).write(to: folder.appendingPathComponent("\(suite)-\(stamp).json"))
        return report
    }
}

/// UAT 24 Nov: a run belongs to the app, not the page, so leaving Benchmarks mid-run and coming
/// back shows the same run (it never stopped; the page used to lose it and offer Run again).
@MainActor @Observable
final class BenchSession {
    var suite = "general"
    var repeats = 1
    private(set) var running: Task<Void, Never>?
    private(set) var live: [CaseRun] = []
    var report: BenchReport?
    private(set) var problem: String?
    var saved: [AppModel.SavedBench] = []
    /// The case running now: a slow one (a sandbox command waiting out its time limit) no longer
    /// looks like a hang (UAT 24 Nov).
    struct Current: Equatable {
        var name: String
        var position: Int
        var total: Int
        var since: Date
    }
    private(set) var current: Current?

    var isRunning: Bool { running != nil }

    func start(_ model: AppModel) {
        guard running == nil else { return }
        live = []
        report = nil
        problem = nil
        current = nil
        let (suite, repeats) = (suite, repeats)
        running = Task {
            defer { current = nil }
            do {
                report = try await model.runBenchmark(
                    suite: suite,
                    repeats: repeats,
                    started: { name, position, total in
                        Task { @MainActor in
                            self.current = Current(
                                name: name,
                                position: position,
                                total: total,
                                since: Date()
                            )
                        }
                    },
                    progress: { caseRun in
                        Task { @MainActor in self.live.append(caseRun) }
                    }
                )
                saved = model.savedBenchmarks()
            } catch is CancellationError {
                problem = "Stopped."
            } catch {
                problem = AppModel.message(error)
            }
            running = nil
        }
    }

    func stop() { running?.cancel() }
}

struct BenchmarksScreen: View {
    @Environment(AppModel.self) private var model

    static let suites = [
        ("general", "General"), ("code", "Code"), ("research", "Research"), ("writing", "Writing"),
        ("all", "All"),
    ]

    var body: some View {
        @Bindable var session = model.bench
        let report = session.report
        let live = session.live
        let saved = session.saved
        let suite = session.suite
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Picker("Suite", selection: $session.suite) {
                    ForEach(Self.suites, id: \.0) { Text($0.1).tag($0.0) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 420)
                .accessibilityIdentifier("bench.suite")
                .disabled(session.isRunning)
                Stepper("Repeats: \(session.repeats)", value: $session.repeats, in: 1...5).fixedSize()
                    .disabled(session.isRunning)
                Spacer()
                if session.isRunning {
                    Button("Stop") { session.stop() }
                } else {
                    Button("Run", systemImage: "play.fill") { session.start(model) }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.installedModels.isEmpty)
                        .accessibilityIdentifier("bench.run")
                }
            }
            Text(
                "\(BenchCase.suite(suite).filter { !$0.web }.count) cases on the default model (\(model.defaultModelID ?? "none installed")). Tasks queue behind it while it runs. Sandbox cases need Apple Container; web cases run from the command line (`minions-mlx bench --suite web`)."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(3)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let problem = session.problem { Text(problem).foregroundStyle(.orange).font(.callout) }
            if let report, let summary = report.summaries.first {
                GroupBox {
                    HStack(spacing: 24) {
                        stat("Passed", "\(summary.passes)/\(summary.runs)")
                        stat("Tokens/s", summary.tokensPerSecond.map { String(format: "%.1f", $0) } ?? "–")
                        stat(
                            "Median time",
                            summary.medianWallMS.map { String(format: "%.1f s", Double($0) / 1000) } ?? "–"
                        )
                        stat("First token", summary.medianFirstTokenMS.map { "\($0) ms" } ?? "–")
                        if !report.skipped.isEmpty { stat("Skipped", "\(report.skipped.count)") }
                    }
                }
                .accessibilityIdentifier("bench.summary")
            }
            if let current = session.current {
                TimelineView(.periodic(from: current.since, by: 1)) { context in
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(current.name).lineLimit(1)
                        Text("case \(current.position) of \(current.total)").font(.caption).foregroundStyle(
                            .secondary
                        )
                        Spacer()
                        Text(
                            Duration.seconds(context.date.timeIntervalSince(current.since)).formatted(
                                .time(pattern: .minuteSecond)
                            )
                        )
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    }
                }
                .help(
                    "Running now. A sandbox case can wait out a command's time limit (2 minutes by default)."
                )
                .accessibilityIdentifier("bench.current")
                .tweakTag("benchmarks.current")
            }
            // UAT 24 Nov: results above, Earlier runs below, with a draggable divider between, so
            // the history pane can grow with the history. A List, not a Table: on this page a
            // Table collapsed the whole window's layout.
            VSplitView {
                List(report?.runs ?? live, id: \.rowID) { run in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 12) {
                            Image(systemName: run.pass ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(run.pass ? .green : .red)
                            Text(run.name).lineLimit(1)
                            Text(run.taskType.capitalized).font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            // BUG-08: a case that never ran has no time.
                            Text(run.error == nil ? String(format: "%.1f s", Double(run.wallMS) / 1000) : "–")
                                .monospacedDigit()
                            Text(run.completionTokens.map { "\($0) tok" } ?? "–").monospacedDigit().frame(
                                width: 80,
                                alignment: .trailing
                            )
                            Text("\(run.toolCalls) tools").font(.caption).foregroundStyle(.secondary).frame(
                                width: 60,
                                alignment: .trailing
                            )
                        }
                        // BUG-02: why a case failed, on the row (it was only a tooltip).
                        if let error = run.error {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .lineLimit(2)
                                .truncationMode(.tail)
                                .textSelection(.enabled)
                                .padding(.leading, 28)
                                .accessibilityIdentifier("bench.case.error")
                        }
                    }
                    .help(run.error ?? "")
                    .frame(minHeight: 24)
                }
                .frame(minHeight: 120, idealHeight: 320, maxHeight: .infinity)
                .overlay {
                    if (report?.runs ?? live).isEmpty, !session.isRunning {
                        ContentUnavailableView(
                            "No Results",
                            systemImage: "speedometer",
                            description: Text("Choose a suite and click Run. Earlier runs are listed below.")
                        )
                    }
                }
                .accessibilityIdentifier("bench.table")
                if !saved.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Earlier runs (\(saved.count))").font(.headline).padding(.top, 8)
                        // Every row is bounded to the page width: an unbounded one-line row made
                        // the split view collapse the sidebar and blank the page.
                        List(saved) { item in
                            let s = item.report.summaries.first
                            Button {
                                session.report = item.report
                            } label: {
                                Text(
                                    "\(item.date.formatted(date: .abbreviated, time: .shortened)) · \(item.report.suite) · \(s.map { "\($0.passes)/\($0.runs)" } ?? "?") passed · \(s?.tokensPerSecond.map { String(format: "%.1f", $0) } ?? "–") tok/s"
                                )
                                .lineLimit(1)
                                .truncationMode(.tail)
                            }
                            .buttonStyle(.inlineLink)
                            .help("Show this run's results above")
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .accessibilityIdentifier("bench.earlier")
                    }
                    .frame(minHeight: 80, idealHeight: 140, maxHeight: .infinity)
                    .tweakTag("benchmarks.earlier")
                }
            }
        }
        .padding(16)
        // Bound the width: the long description otherwise asked for its one-line width, and the
        // split view collapsed the sidebar and pushed the page off-screen.
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { if !session.isRunning { session.saved = model.savedBenchmarks() } }
        .tweakTag("benchmarks.page")
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.weight(.semibold)).monospacedDigit()
        }
    }
}

/// A run is one case × config × repeat: that triple is its identity in the list.
extension CaseRun {
    fileprivate var rowID: String { "\(name)#\(config)#\(self.repeat)" }
}
