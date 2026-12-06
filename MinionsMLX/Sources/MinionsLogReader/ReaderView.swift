import Charts
import MinionsCore
import MinionsDiagnosticsFormat
import MinionsLogReaderCore
import SwiftUI

struct ReaderView: View {
    @Environment(ReaderModel.self) private var model
    @FocusState private var searchFocused: Bool
    @State private var dropTargeted = false

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            List(model.pages, selection: $model.page) { page in
                Label(page.rawValue, systemImage: page.symbol)
                    .badge(badge(page))
                    .tag(page)
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200)
            .disabled(!model.isOpen)
        } detail: {
            Group {
                if model.isOpen {
                    page
                } else {
                    EmptyBundleView()
                }
            }
            .navigationTitle(model.title)
            .navigationSubtitle(model.status ?? "")
        }
        .searchable(text: $model.search, placement: .toolbar, prompt: "Search records")
        .searchFocused($searchFocused)
        .onChange(of: model.focusSearch) { searchFocused = true }
        .toolbar {
            ToolbarItem {
                Button("Open", systemImage: "folder") { model.chooseBundle() }
                    .help("Open a debug bundle, Feedback report or audit export (⌘O)")
            }
            ToolbarItem {
                Button("Export Redacted Copy", systemImage: "square.and.arrow.up") { model.exportRedacted() }
                    .disabled(model.bundle == nil)
                    .help("Save a copy with every PII hit replaced (⇧⌘E)")
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let usable = urls.filter {
                ["zip", "md", "markdown", "jsonl"].contains($0.pathExtension.lowercased())
            }
            guard !usable.isEmpty else { return false }
            model.open(usable)
            return true
        } isTargeted: {
            dropTargeted = $0
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 3).padding(6)
            }
        }
        .alert(
            "Couldn't open that",
            isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })
        ) {
            Button("OK") { model.error = nil }
        } message: {
            Text(model.error ?? "")
        }
    }

    @ViewBuilder private var page: some View {
        switch model.page {
        case .overview: OverviewPage()
        case .report: FeedbackReportPage()
        case .diagnose: DiagnosePage()
        case .timeline: TimelinePage()
        case .tasks: TasksPage()
        case .tools: ToolCallsPage()
        case .transcripts: TranscriptsPage()
        case .audit: AuditPage()
        case .system: SystemPage()
        case .pii: PIIPage()
        case .model: ModelPage()
        case .benchmarks, .sandbox, .web, .messaging:
            RecordsPage(category: model.page.category ?? .model)
        }
    }

    private func badge(_ page: ReaderPage) -> Int {
        switch page {
        case .pii: model.hits.count
        case .tools: model.index?.toolCalls.count ?? 0
        case .tasks: model.index?.tasks.count ?? 0
        default: 0
        }
    }
}

struct EmptyBundleView: View {
    @Environment(ReaderModel.self) private var model

    var body: some View {
        ContentUnavailableView {
            Label(
                model.opening ? "Opening…" : "Drop a debug bundle or Feedback report here",
                systemImage: "doc.zipper"
            )
        } description: {
            Text(
                "Open an MLX-Minions debug bundle (.zip) made with Help › Export Debug Bundle in the telemetry build. Bundles hold prompts, tool data and file paths: check the PII scan before you share one.\n\nFrom a release build, open its Help & Feedback report (.md), with the Audit page's export (.jsonl) if you have it: select both to open them together."
            )
        } actions: {
            Button("Open…") { model.chooseBundle() }
                .disabled(model.opening)
        }
    }
}

// MARK: Feedback report (D-130)

/// A release build's Help & Feedback report, as sent: Markdown, already redacted on the tester's Mac.
struct FeedbackReportPage: View {
    @Environment(ReaderModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let f = model.feedback {
                    Label(
                        [
                            f.version.map { "Version \($0)" }, f.build.map { "build \($0)" },
                            f.commit.map { "commit \($0)" },
                        ]
                        .compactMap { $0 }.joined(separator: ", ").nilIfEmpty
                            ?? "No version line in the report",
                        systemImage: "info.circle"
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    Text(f.report)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(16)
        }
    }
}

extension String {
    fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: Overview

struct OverviewPage: View {
    @Environment(ReaderModel.self) private var model

    var body: some View {
        if let bundle = model.bundle, let index = model.index {
            let m = bundle.manifest
            Form {
                Section("Integrity") {
                    Label(
                        model.integrityOK
                            ? "All \(m.files.count) files match the manifest"
                            : "\(bundle.integrity.values.filter { $0 != .ok }.count) of \(m.files.count) files don't match the manifest",
                        systemImage: model.integrityOK ? "checkmark.seal.fill" : "xmark.seal.fill"
                    )
                    .foregroundStyle(model.integrityOK ? Color.green : Color.red)
                    if m.redacted { Label("This is a redacted copy", systemImage: "eye.slash") }
                }
                if !index.warnings.isEmpty || !model.hits.isEmpty
                    || model.audit?.verification?.isIntact == false
                {
                    Section("Warnings") {
                        ForEach(index.warnings, id: \.self) {
                            Label($0, systemImage: "exclamationmark.triangle")
                        }
                        if model.audit?.verification?.isIntact == false {
                            Label("The audit chain is broken", systemImage: "link.badge.plus")
                        }
                        if !model.hits.isEmpty {
                            Button {
                                model.page = .pii
                            } label: {
                                Label(
                                    plural(model.hits.count, "possible PII hit"),
                                    systemImage: "eye.trianglebadge.exclamationmark"
                                )
                            }
                            .buttonStyle(.link)
                        }
                    }
                }
                Section("Build") {
                    LabeledContent("Version", value: "\(m.app.version) (\(m.app.build))")
                    LabeledContent("Commit", value: m.app.gitSHA)
                    LabeledContent("Configuration", value: m.app.configuration)
                    LabeledContent("macOS", value: m.system.macOS)
                    LabeledContent("Chip", value: m.system.chip)
                }
                Section("Records") {
                    LabeledContent("Time range", value: "\(m.timeRange.start) → \(m.timeRange.end)")
                    LabeledContent("Launches", value: "\(m.launches.count)")
                    LabeledContent("Records", value: "\(index.records.count)")
                    LabeledContent("Tasks", value: "\(index.tasks.count)")
                    ForEach(counts(index), id: \.0) { cat, count in
                        LabeledContent {
                            Text("\(count)")
                        } label: {
                            Label(cat.rawValue, systemImage: "circle.fill").foregroundStyle(cat.tint)
                        }
                    }
                }
                Section("Files") {
                    ForEach(m.files, id: \.path) { file in
                        let state = bundle.integrity[file.path] ?? .missing
                        LabeledContent {
                            Text(
                                "\(ByteCountFormatter.string(fromByteCount: Int64(file.bytes), countStyle: .file))"
                            )
                        } label: {
                            Label(file.path, systemImage: state == .ok ? "checkmark.circle" : "xmark.octagon")
                                .foregroundStyle(state == .ok ? Color.primary : Color.red)
                                .help(state.rawValue)
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
    }

    private func counts(_ index: BundleIndex) -> [(TelemetryCategory, Int)] {
        var counts: [TelemetryCategory: Int] = [:]
        for record in index.records { counts[record.envelope.cat, default: 0] += 1 }
        return TelemetryCategory.allCases.compactMap { cat in counts[cat].map { (cat, $0) } }
    }
}

// MARK: Timeline

struct TimelinePage: View {
    @Environment(ReaderModel.self) private var model
    @State private var category: TelemetryCategory?
    @State private var selection: String?

    var body: some View {
        @Bindable var model = model
        let records = (model.index?.records ?? []).filter {
            (category == nil || $0.envelope.cat == category) && model.matches($0)
        }
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack {
                    Picker("Category", selection: $category) {
                        Text("All categories").tag(TelemetryCategory?.none)
                        ForEach(TelemetryCategory.allCases, id: \.self) {
                            Text($0.rawValue).tag(Optional($0))
                        }
                    }
                    .fixedSize()
                    if let corr = model.corr {
                        Button("Chain \(corr)", systemImage: "xmark.circle") { model.corr = nil }
                            .help("Stop highlighting this task's chain")
                    }
                    Spacer()
                    Text(plural(records.count, "record")).foregroundStyle(.secondary)
                }
                .padding(8)
                ScrollViewReader { proxy in
                    List(records, selection: $selection) { record in
                        RecordRow(
                            record: record,
                            highlighted: record.envelope.corr != nil && record.envelope.corr == model.corr
                        )
                        .tag(record.id)
                        .id(record.id)
                    }
                    .onChange(of: model.jumpTo, initial: true) {
                        guard let id = model.jumpTo else { return }
                        selection = id
                        proxy.scrollTo(id, anchor: .center)
                        model.jumpTo = nil
                    }
                }
            }
            .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            RecordDetail(
                record: records.first { $0.id == selection }
                    ?? model.index?.records.first { $0.id == selection }
            )
            .frame(width: 340)
            .frame(maxHeight: .infinity)
        }
        .onChange(of: selection) {
            if let corr = model.index?.records.first(where: { $0.id == selection })?.envelope.corr {
                model.corr = corr
            }
        }
    }
}

struct RecordRow: View {
    let record: BundleRecord
    var highlighted = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(record.time).monospacedDigit().foregroundStyle(.secondary)
            Text(record.envelope.cat.rawValue)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 5)
                .background(record.envelope.cat.tint.opacity(0.2), in: .capsule)
                .foregroundStyle(record.envelope.cat.tint)
            Text(record.envelope.event).fontWeight(.medium)
            Text(record.summary).foregroundStyle(.secondary).lineLimit(1)
        }
        .font(.callout)
        .listRowBackground(highlighted ? Color.accentColor.opacity(0.12) : nil)
    }
}

struct RecordDetail: View {
    let record: BundleRecord?

    var body: some View {
        if let record {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("\(record.file):\(record.line)").font(.caption).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Spacer()
                    Button("Copy as JSON", systemImage: "doc.on.doc") { copyToPasteboard(record.prettyJSON) }
                }
                ScrollView {
                    Text(record.prettyJSON)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(10)
        } else {
            ContentUnavailableView("Select a record", systemImage: "doc.text")
        }
    }
}

// MARK: Tasks & runs

struct TasksPage: View {
    @Environment(ReaderModel.self) private var model

    var body: some View {
        List {
            ForEach(model.index?.tasks ?? []) { task in
                Section {
                    ForEach(task.runs) { run in
                        DisclosureGroup {
                            ForEach(run.records.filter(model.matches)) { record in
                                Button {
                                    model.show(record)
                                } label: {
                                    RecordRow(record: record)
                                }
                                .buttonStyle(.plain)
                            }
                        } label: {
                            HStack {
                                Text(
                                    run.started.split(separator: "T").last.map { String($0.prefix(12)) } ?? ""
                                )
                                .monospacedDigit().foregroundStyle(.secondary)
                                Text(run.agentName.isEmpty ? "Run" : run.agentName)
                                Text(run.model).foregroundStyle(.secondary)
                                Text(plural(run.records.count, "record")).foregroundStyle(.tertiary)
                                Spacer()
                                Text(run.cause ?? "no end recorded").bold()
                                    .foregroundStyle(
                                        run.cause == "completed"
                                            ? Color.green : run.cause == nil ? Color.secondary : Color.orange
                                    )
                            }
                        }
                        if let reason = run.reason, !reason.isEmpty {
                            Text(reason).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                } header: {
                    HStack {
                        Text("Task \(task.corr)").textSelection(.enabled)
                        Text(task.id.uuidString).foregroundStyle(.tertiary).textSelection(.enabled)
                        Spacer()
                        Text("\(task.runs.count) run\(task.runs.count == 1 ? "" : "s")")
                    }
                }
            }
        }
        .overlay {
            if model.index?.tasks.isEmpty ?? true {
                ContentUnavailableView("No tasks recorded", systemImage: "list.bullet")
            }
        }
    }
}

// MARK: Tool calls

struct ToolCallsPage: View {
    @Environment(ReaderModel.self) private var model
    @State private var order = [KeyPathComparator(\BundleIndex.ToolCall.ts)]
    @State private var selection: String?

    var body: some View {
        let calls = (model.index?.toolCalls ?? [])
            .filter {
                model.search.isEmpty
                    || "\($0.tool) \($0.outcome) \($0.args) \($0.result)".localizedCaseInsensitiveContains(
                        model.search
                    )
            }
            .sorted(using: order)
        VSplitView {
            Table(calls, selection: $selection, sortOrder: $order) {
                TableColumn("Time", value: \.ts) { Text($0.record.time).monospacedDigit() }.width(100)
                TableColumn("Tool", value: \.tool)
                TableColumn("Outcome", value: \.outcome) { call in
                    Text(call.outcome).foregroundStyle(call.outcome == "ok" ? Color.primary : Color.orange)
                }
                TableColumn("ms", value: \.ms) { Text("\($0.ms)").monospacedDigit() }.width(70)
                TableColumn("Task") { Text($0.record.envelope.corr ?? "") }.width(100)
            }
            .frame(minHeight: 200)
            if let call = calls.first(where: { $0.id == selection }) {
                VStack(alignment: .leading) {
                    HStack {
                        Text(call.tool).font(.headline)
                        Spacer()
                        Button("Show in Timeline") { model.show(call.record) }
                        Button("Copy as JSON", systemImage: "doc.on.doc") {
                            copyToPasteboard(call.record.prettyJSON)
                        }
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Arguments").font(.caption).foregroundStyle(.secondary)
                            Text(call.args).font(.system(.callout, design: .monospaced)).textSelection(
                                .enabled
                            )
                            Text("Result").font(.caption).foregroundStyle(.secondary)
                            Text(call.result.isEmpty ? "—" : call.result).font(
                                .system(.callout, design: .monospaced)
                            )
                            .textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, minHeight: 160)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: Transcripts

struct TranscriptsPage: View {
    @Environment(ReaderModel.self) private var model
    @State private var task: UUID?

    var body: some View {
        let tasks = (model.index?.tasks ?? []).filter {
            $0.records.contains { $0.envelope.cat == .transcripts }
        }
        VStack(spacing: 0) {
            HStack {
                Picker("Task", selection: $task) {
                    Text("Choose a task").tag(UUID?.none)
                    ForEach(tasks) {
                        Text("\($0.corr) · \($0.runs.first?.agentName ?? "")").tag(Optional($0.id))
                    }
                }
                .fixedSize()
                Spacer()
            }
            .padding(8)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(
                        tasks.first { $0.id == task }?.records.filter { $0.envelope.cat == .transcripts }
                            ?? []
                    ) {
                        TranscriptEntry(record: $0)
                    }
                }
                .padding()
            }
        }
        .onAppear { if task == nil { task = tasks.first?.id } }
        .overlay {
            if tasks.isEmpty { ContentUnavailableView("No transcripts recorded", systemImage: "text.bubble") }
        }
    }
}

struct TranscriptEntry: View {
    let record: BundleRecord

    var body: some View {
        let e = record.envelope
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text(record.time).font(.caption).monospacedDigit().foregroundStyle(.tertiary)
            }
            switch e.event {
            case "context":
                DisclosureGroup("System prompt (\(e["messages"] ?? "0") messages)") { body(e["system"]) }
                if let last = e["last"], !last.isEmpty { body(last) }
            case "assistant":
                if let thinking = e["thinking"], !thinking.isEmpty {
                    DisclosureGroup("Thinking") { body(thinking).foregroundStyle(.secondary) }
                }
                if let text = e["text"], !text.isEmpty { body(text) }
                if let calls = e["calls"], !calls.isEmpty {
                    body(calls).font(.system(.callout, design: .monospaced))
                }
            default:
                body(e["content"] ?? record.summary).font(.system(.callout, design: .monospaced))
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(e.event == "assistant" ? 0.6 : 0.3), in: .rect(cornerRadius: 8))
    }

    private var title: String {
        switch record.envelope.event {
        case "context": "Context"
        case "assistant": "Assistant"
        case "tool": "Tool · \(record.envelope["tool"] ?? "")"
        default: record.envelope.event
        }
    }

    private func body(_ text: String?) -> some View {
        Text(text ?? "").textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: Plain category pages (model, benchmarks, sandbox, web, messaging)

struct RecordsPage: View {
    @Environment(ReaderModel.self) private var model
    let category: TelemetryCategory
    @State private var selection: String?

    var body: some View {
        let records = (model.index?.records ?? []).filter { $0.envelope.cat == category && model.matches($0) }
        HStack(spacing: 0) {
            List(records, selection: $selection) { RecordRow(record: $0).tag($0.id) }
                .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    if records.isEmpty {
                        ContentUnavailableView("No \(category.rawValue) records", systemImage: "tray")
                    }
                }
            Divider()
            RecordDetail(record: records.first { $0.id == selection })
                .frame(width: 340)
                .frame(maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: Audit

struct AuditPage: View {
    @Environment(ReaderModel.self) private var model

    var body: some View {
        let audit = model.audit
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if let v = audit?.verification {
                    Label(
                        v.isIntact
                            ? "Hash chain intact: \(v.entryCount) entries"
                            : "Hash chain broken at entry \(v.firstBreak?.sequence ?? 0) (\(v.firstBreak.map { "\($0.reason)" } ?? ""))",
                        systemImage: v.isIntact ? "checkmark.seal.fill" : "xmark.seal.fill"
                    )
                    .foregroundStyle(v.isIntact ? Color.green : Color.red)
                } else {
                    Label(audit?.error ?? "No audit entries", systemImage: "questionmark.circle")
                }
                if let error = audit?.error, audit?.verification != nil {
                    Text(error).foregroundStyle(.secondary)
                }
            }
            .padding(10)
            let breakAt = audit?.verification?.firstBreak?.sequence
            Table(
                (audit?.entries ?? []).filter {
                    model.search.isEmpty
                        || "\($0.action.rawValue) \($0.outcome.rawValue)".localizedCaseInsensitiveContains(
                            model.search
                        )
                }
            ) {
                TableColumn("#") {
                    Text("\($0.sequence)").monospacedDigit().foregroundStyle(
                        $0.sequence == breakAt ? Color.red : Color.primary
                    )
                }
                .width(60)
                TableColumn("Time") {
                    Text(
                        Date(timeIntervalSince1970: Double($0.timestampMs) / 1000),
                        format: .dateTime.hour().minute().second()
                    )
                }
                .width(90)
                TableColumn("Action") { Text($0.action.rawValue) }
                TableColumn("Outcome") { Text($0.outcome.rawValue) }.width(70)
                TableColumn("Actor") { Text(actor($0.actor)) }
                TableColumn("Task") { Text($0.taskID?.uuidString.prefix(8).lowercased() ?? "") }.width(90)
            }
        }
    }

    private func actor(_ actor: AuditActor) -> String {
        switch actor {
        case .user: "user"
        case .system: "system"
        case .agent(_, let name): name
        }
    }
}

// MARK: System & settings

struct SystemPage: View {
    @Environment(ReaderModel.self) private var model
    @State private var file = "system.json"

    var body: some View {
        let files = model.bundle?.otherFiles ?? []
        VStack(alignment: .leading, spacing: 0) {
            Picker("File", selection: $file) {
                ForEach(files, id: \.self) { Text($0).tag($0) }
            }
            .fixedSize()
            .padding(8)
            ScrollView {
                Text(
                    model.bundle?.data(file).map { String(decoding: $0.prefix(2_000_000), as: UTF8.self) }
                        ?? ""
                )
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
        }
        .onAppear { if !files.contains(file), let first = files.first { file = first } }
    }
}

// MARK: PII scan

struct PIIPage: View {
    @Environment(ReaderModel.self) private var model

    var body: some View {
        let hits = model.hits.filter {
            model.search.isEmpty
                || "\($0.kind.rawValue) \($0.match) \($0.file)".localizedCaseInsensitiveContains(model.search)
        }
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label(
                    model.hits.isEmpty
                        ? "No PII found"
                        : "\(plural(model.hits.count, "possible PII hit")) in \(plural(Set(model.hits.map(\.file)).count, "file"))",
                    systemImage: model.hits.isEmpty ? "checkmark.shield" : "exclamationmark.shield"
                )
                Spacer()
                Button("Export Redacted Copy…", systemImage: "square.and.arrow.up") { model.exportRedacted() }
            }
            .padding(10)
            List {
                ForEach(PIIKind.allCases, id: \.self) { kind in
                    let group = hits.filter { $0.kind == kind }
                    if !group.isEmpty {
                        Section("\(kind.rawValue) (\(group.count))") {
                            ForEach(group, id: \.self) { hit in
                                HStack {
                                    Text(hit.match).font(.system(.callout, design: .monospaced))
                                        .textSelection(.enabled)
                                    Spacer()
                                    if let record = model.record(file: hit.file, line: hit.line) {
                                        Button("\(hit.file):\(hit.line)") { model.show(record) }.buttonStyle(
                                            .link
                                        )
                                    } else {
                                        Text("\(hit.file):\(hit.line)").foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: Model

/// Swift Charts over each `generated` record (spec §6 Model): decode and prompt speed, tokens and
/// time per generation, numbered in bundle order (each launch's clock restarts, so not by time).
struct ModelPage: View {
    @Environment(ReaderModel.self) private var model

    private struct Point: Identifiable {
        var id: String
        var n: Int
        var g: BundleIndex.Generation
    }

    var body: some View {
        let points = (model.index?.generations ?? []).enumerated().map {
            Point(id: $0.element.id, n: $0.offset + 1, g: $0.element)
        }
        VSplitView {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if points.isEmpty {
                        ContentUnavailableView(
                            "No generations recorded",
                            systemImage: "chart.xyaxis.line",
                            description: Text("The model's `generated` records feed these charts.")
                        )
                        .frame(maxWidth: .infinity)
                    } else {
                        summary(points.map(\.g))
                        chart("Decode speed (tokens/s)") {
                            Chart(points.filter { $0.g.decodeTokensPerSecond != nil }) { p in
                                LineMark(
                                    x: .value("Generation", p.n),
                                    y: .value("tok/s", p.g.decodeTokensPerSecond ?? 0)
                                )
                                .foregroundStyle(by: .value("Model", p.g.model))
                                PointMark(
                                    x: .value("Generation", p.n),
                                    y: .value("tok/s", p.g.decodeTokensPerSecond ?? 0)
                                )
                                .foregroundStyle(by: .value("Model", p.g.model))
                                .symbol(
                                    by: .value("Waited for a slot", p.g.waitedForSlot ? "waited" : "no wait")
                                )
                            }
                        }
                        chart("Prompt speed (tokens/s)") {
                            Chart(points.filter { $0.g.promptTokensPerSecond != nil }) { p in
                                PointMark(
                                    x: .value("Generation", p.n),
                                    y: .value("tok/s", p.g.promptTokensPerSecond ?? 0)
                                )
                                .foregroundStyle(by: .value("Model", p.g.model))
                            }
                        }
                        chart("Tokens per generation") {
                            Chart(points) { p in
                                BarMark(x: .value("Generation", p.n), y: .value("Tokens", p.g.promptTokens))
                                    .foregroundStyle(by: .value("Kind", "prompt"))
                                BarMark(
                                    x: .value("Generation", p.n),
                                    y: .value("Tokens", p.g.completionTokens)
                                )
                                .foregroundStyle(by: .value("Kind", "completion"))
                            }
                        }
                        chart("Time per generation (s)") {
                            Chart(points) { p in
                                BarMark(
                                    x: .value("Generation", p.n),
                                    y: .value("Seconds", Double(p.g.ms) / 1000)
                                )
                                .foregroundStyle(by: .value("Model", p.g.model))
                            }
                        }
                        Text("Model load and memory aren't recorded yet, so they aren't charted.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .frame(maxWidth: .infinity, minHeight: 260, maxHeight: .infinity)
            RecordsPage(category: .model)
                .frame(maxWidth: .infinity, minHeight: 160, maxHeight: .infinity)
        }
        // A split view sizes to its content's ideal width; fill the page instead.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func summary(_ gens: [BundleIndex.Generation]) -> some View {
        let speeds = gens.compactMap(\.decodeTokensPerSecond).sorted()
        let median = speeds.isEmpty ? nil : speeds[speeds.count / 2]
        return HStack(spacing: 28) {
            stat("Generations", "\(gens.count)")
            stat("Median decode", median.map { String(format: "%.1f tok/s", $0) } ?? "—")
            stat("Completion tokens", "\(gens.reduce(0) { $0 + $1.completionTokens })")
            stat("Waited for a slot", "\(gens.filter(\.waitedForSlot).count)")
        }
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.title3.weight(.semibold)).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func chart(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            content().frame(height: 160)
        }
    }
}
