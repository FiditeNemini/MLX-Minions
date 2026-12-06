import AppKit
import MinionsCore
import MinionsEngine
import MinionsPresentation
import SwiftUI
import UniformTypeIdentifiers

/// The Safety Monitor window (D-065): owner-only, full detail, in-process. A sidebar of tasks
/// (Live first, then history, searchable) beside the selected one's timeline: the request, each
/// turn's reasoning (folded), replies, tool calls with arguments and results, web requests and
/// refusals, with risk flags. Read-only except for the explicit, audited Pause All Agents.
/// Everything shown is untrusted text drawn verbatim: nothing is rendered as markup or opened.
struct SafetyMonitorWindow: View {
    @Environment(AppModel.self) private var model
    @State private var selection: Selection? = .live
    @State private var query = ""
    @State private var found: [UUID]?
    @State private var flaggedOnly = false
    @State private var exportMessage: String?

    enum Selection: Hashable {
        case live
        case task(UUID)
    }

    /// Tasks listed: the search's hits, or the newest from the app's task list.
    private var listed: [TaskRecord] {
        let tasks: [TaskRecord] =
            if let found {
                found.compactMap { model.tasks.task($0) }
            } else {
                Array(model.tasks.tasks.prefix(300))
            }
        return flaggedOnly ? tasks.filter { model.flaggedTasks[$0.id] != nil } : tasks
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Label("Live", systemImage: "dot.radiowaves.left.and.right")
                    .tag(Selection.live)
                    .tweakTag("monitor.sidebar.live")
                Section(found == nil ? "Tasks" : "Matches") {
                    ForEach(listed) { task in
                        MonitorTaskRow(task: task, severity: model.flaggedTasks[task.id])
                            .tag(Selection.task(task.id))
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 280)
            .tweakTag("monitor.sidebar")
        } detail: {
            VStack(spacing: 0) {
                ApprovalBanner()
                switch selection {
                case .task(let id): MonitorTimelineView(taskIDs: [id], flaggedOnly: flaggedOnly, live: false)
                case .live, nil:
                    VSplitView {
                        // UAT 26 Nov: the map takes most of the window; the live list below.
                        MonitorMapPanel { selection = .task($0) }
                            .frame(minHeight: 260, idealHeight: 560, maxHeight: .infinity)
                            .frame(maxWidth: .infinity)
                        MonitorTimelineView(taskIDs: liveTaskIDs, flaggedOnly: flaggedOnly, live: true)
                            .frame(minHeight: 140, idealHeight: 200)
                            .frame(maxWidth: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            // UAT 26 Nov: the detail fills the window (it shrank to its content's width).
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .searchable(text: $query, placement: .sidebar, prompt: "Search requests, steps and tools")
        .task(id: query) { await search() }
        // UAT 26 Nov: the map needs the agents even when no other page has read them yet.
        .task { if model.agents.isEmpty { await model.loadAgents() } }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    model.setAgentsPaused(!model.agentsPaused)
                } label: {
                    if model.agentsPaused {
                        Label("Resume Agents", systemImage: "play.fill")
                    } else {
                        Label("Pause All Agents", systemImage: "pause.fill")
                    }
                }
                .help(
                    model.agentsPaused
                        ? "Let held tool calls run and queued tasks start again"
                        : "Running tasks finish their current turn, then hold their tool calls; nothing new starts"
                )
                .tint(model.agentsPaused ? nil : .red)
                .tweakTag("monitor.toolbar.pause")
            }
            ToolbarItem {
                Toggle(isOn: $flaggedOnly) {
                    Label("Flagged Only", systemImage: "flag")
                }
                .help("Show only flagged tasks and entries")
                .tweakTag("monitor.toolbar.flagged")
            }
            ToolbarItem {
                Button {
                    export()
                } label: {
                    Label("Export…", systemImage: "square.and.arrow.up")
                }
                .help("Export the listed tasks as JSON Lines, one line per model turn, for training")
                .tweakTag("monitor.toolbar.export")
            }
        }
        .alert(
            "Export",
            isPresented: Binding(get: { exportMessage != nil }, set: { if !$0 { exportMessage = nil } })
        ) {
            Button("OK") { exportMessage = nil }
        } message: {
            Text(exportMessage ?? "")
        }
        .navigationTitle(model.agentsPaused ? "Safety Monitor — Agents Paused" : "Safety Monitor")
        .appTheme(model.theme)
        .task { model.agentsPaused = await model.queue.isPaused }
        // Flags for the listed history, read once in the background (live ones arrive by event).
        .task(id: listed.count) { await model.scanRiskFlags(listed.map(\.id)) }
    }

    /// Running, waiting and queued tasks, then whatever finished in the last ten minutes.
    private var liveTaskIDs: [UUID] {
        let recent = Date().addingTimeInterval(-600)
        return model.tasks.tasks.filter { !$0.state.isTerminal || ($0.finishedAt ?? .distantPast) > recent }
            .prefix(12).map(\.id)
    }

    private func search() async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            found = nil
            return
        }
        try? await Task.sleep(for: .milliseconds(250))  // typing: wait for a pause
        guard !Task.isCancelled else { return }
        found = (try? await model.monitor.search(text)) ?? []
    }

    private func export() {
        let ids: [UUID]
        switch selection {
        case .task(let id): ids = [id]
        case .live, nil: ids = listed.map(\.id)
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "jsonl") ?? .json]
        panel.nameFieldStringValue = "minions-turns-\(Date().formatted(.iso8601.year().month().day())).jsonl"
        panel.message =
            "Every model turn of \(ids.count) task\(ids.count == 1 ? "" : "s"), in full: reasoning, tool calls and results."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // NSSavePanel already asked about replacing; the export itself never overwrites.
        try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
        Task {
            do {
                let lines = try await model.monitor.exportTraining(taskIDs: ids, to: url)
                exportMessage = "Wrote \(lines) turn\(lines == 1 ? "" : "s") to \(url.lastPathComponent)."
            } catch {
                exportMessage = "Couldn't export: \(error.localizedDescription)"
            }
        }
    }
}

/// One task in the sidebar: agent, request's first line, state and its highest flag.
private struct MonitorTaskRow: View {
    @Environment(AppModel.self) private var model
    let task: TaskRecord
    let severity: RiskSeverity?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            FlagDot(severity: severity)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: task.request.split(whereSeparator: \.isNewline).first.map(String.init) ?? "")
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: "\(agentName) · \(task.state.rawValue)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .tweakTag("monitor.sidebar.task")
    }

    private var agentName: String {
        task.agentSnapshot?.name ?? model.agents.first { $0.id == task.agentID }?.name ?? "Agent"
    }
}

private struct FlagDot: View {
    let severity: RiskSeverity?
    var body: some View {
        Image(systemName: severity == nil ? "circle" : "flag.fill")
            .font(.caption)
            .foregroundStyle(severity.map(\.color) ?? Color.secondary.opacity(0.4))
            .accessibilityLabel(severity.map { "\($0.rawValue) risk" } ?? "no flags")
    }
}

extension RiskSeverity {
    var color: Color { self == .high ? .red : .orange }
}

/// The timeline of one task (drill-down) or several merged (Live), refreshed on each status
/// event for them and every two seconds while any is running (holds and reasoning add steps
/// without an event).
private struct MonitorTimelineView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    let taskIDs: [UUID]
    let flaggedOnly: Bool
    let live: Bool
    @State private var timelines: [UUID: MonitorTimeline] = [:]

    private var revision: Int { taskIDs.reduce(0) { $0 &+ (model.revisions[$1] ?? 0) } }

    private var entries: [MonitorEntry] {
        let all = taskIDs.compactMap { timelines[$0] }.flatMap(\.entries).sorted { $0.at < $1.at }
        return flaggedOnly ? all.filter { !$0.flags.isEmpty } : all
    }

    var body: some View {
        Group {
            if taskIDs.isEmpty {
                ContentUnavailableView(
                    "No Live Tasks",
                    systemImage: "dot.radiowaves.left.and.right",
                    description: Text(
                        "Running tasks appear here as they work. Pick a task on the left for its history."
                    )
                )
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            if !live, let id = taskIDs.first, let timeline = timelines[id] {
                                MonitorTaskHeader(timeline: timeline)
                            }
                            ForEach(entries, id: \.self) { entry in
                                MonitorEntryRow(entry: entry, agent: live ? agentName(entry.taskID) : nil)
                                    .id(entry.taskID.uuidString + entry.id)
                            }
                        }
                        .padding(PageMetrics.pagePadding)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .onChange(of: entries.count) {
                        guard live, let last = entries.last else { return }
                        withAnimation { proxy.scrollTo(last.taskID.uuidString + last.id, anchor: .bottom) }
                    }
                }
                .tweakTag("monitor.timeline")
            }
        }
        .task(id: TaskKey(ids: taskIDs, revision: revision)) { await reload() }
        .task(id: taskIDs) {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if taskIDs.contains(where: { model.tasks.task($0)?.state == .running }) { await reload() }
            }
        }
    }

    private struct TaskKey: Hashable {
        var ids: [UUID]
        var revision: Int
    }

    private func reload() async {
        var fresh: [UUID: MonitorTimeline] = [:]
        for id in taskIDs {
            if let timeline = try? await model.monitor.timeline(taskID: id) { fresh[id] = timeline }
        }
        timelines = fresh
        for (id, timeline) in fresh { model.flaggedTasks[id] = timeline.severity }
    }

    private func agentName(_ taskID: UUID) -> String {
        let task = timelines[taskID]?.task
        return task?.agentSnapshot?.name ?? model.agents.first { $0.id == task?.agentID }?.name ?? "Agent"
    }
}

/// A task's drill-down header: who, which model, grants, use of budget, outcome, task-wide flags.
private struct MonitorTaskHeader: View {
    @Environment(AppModel.self) private var model
    let timeline: MonitorTimeline

    var body: some View {
        let task = timeline.task
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                LabeledContent("Agent", value: task.agentSnapshot?.name ?? "—")
                LabeledContent("State", value: task.state.rawValue)
                LabeledContent("Model", value: task.modelID ?? "not run yet")
                LabeledContent(
                    "Grants",
                    value: task.grants.isEmpty
                        ? "none" : task.grants.map(\.rawValue).sorted().joined(separator: ", ")
                )
                LabeledContent(
                    "Used",
                    value:
                        "\(task.usage.steps)/\(task.budget.maxSteps) turns · \(task.usage.tokens)/\(task.budget.maxTokens) tokens · "
                        + "\(Int(task.usage.wallClockSeconds))/\(task.budget.maxWallClockSeconds) s · \(task.usage.toolCalls) tool calls"
                )
                if let reason = task.failureReason {
                    LabeledContent("Failure") { Text(verbatim: reason) }
                }
                if !timeline.taskFlags.isEmpty { FlagChips(flags: timeline.taskFlags) }
                HStack {
                    Button("Open in Tasks") {
                        model.openTask(task.id)
                        NSApp.activate()
                    }
                    Button("Audit Entries") {
                        model.openAudit(task: task.id)
                        NSApp.activate()
                    }
                }
                .controlSize(.small)
            }
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .tweakTag("monitor.timeline.header")
    }
}

private struct FlagChips: View {
    let flags: [RiskFlag]
    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(Array(flags.enumerated()), id: \.offset) { _, flag in
                Label {
                    Text(verbatim: "\(flag.kind.title): \(flag.reason)")
                } icon: {
                    Image(systemName: "flag.fill")
                }
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .foregroundStyle(flag.severity.color)
                .background(flag.severity.color.opacity(0.12), in: Capsule())
            }
        }
        .tweakTag("monitor.entry.flags")
    }
}

/// One entry. Reasoning and anything long are folded and open on demand.
private struct MonitorEntryRow: View {
    @Environment(\.theme) private var theme
    let entry: MonitorEntry
    /// Shown in Live, where entries from several tasks interleave.
    let agent: String?

    private static let foldOver = 600

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: symbol).foregroundStyle(entry.severity?.color ?? Color.secondary)
                Text(verbatim: heading).font(.callout.weight(.medium))
                if let agent { Text(verbatim: "· \(agent)").font(.callout).foregroundStyle(.secondary) }
                Spacer()
                Text(entry.at, format: .dateTime.hour().minute().second())
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if !entry.flags.isEmpty { FlagChips(flags: entry.flags) }
            if !entry.text.isEmpty {
                if entry.kind == .reasoning || entry.text.utf8.count > Self.foldOver {
                    DisclosureGroup {
                        content(entry.text)
                    } label: {
                        Text(verbatim: preview)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else {
                    content(entry.text)
                }
            }
        }
        .padding(10)
        .background(theme.well.opacity(0.5), in: RoundedRectangle(cornerRadius: theme.cornerRadius))
        .overlay {
            if let severity = entry.severity {
                RoundedRectangle(cornerRadius: theme.cornerRadius).strokeBorder(severity.color.opacity(0.6))
            }
        }
        .tweakTag("monitor.entry")
    }

    private func content(_ text: String) -> some View {
        // Control and format characters (bidi overrides, escapes) shown as �, never hidden.
        Text(verbatim: MonitorText.terminalSafe(text, limit: 64 * 1024))
            .font(monospaced ? .caption.monospaced() : .callout)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var monospaced: Bool { [.toolCall, .toolResult, .audit].contains(entry.kind) }

    private var preview: String {
        let first = MonitorText.terminalSafe(
            entry.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? "",
            limit: 200
        )
        return entry.kind == .reasoning ? "Reasoning: " + first : first
    }

    private var heading: String {
        switch entry.kind {
        case .request: "Request"
        case .reasoning: "Reasoning"
        case .reply: "Reply"
        case .toolCall: "Calls \(entry.label)"
        case .toolResult: "Result of \(entry.label.isEmpty ? "tool" : entry.label)"
        case .question: "Asks you"
        case .answer: "Your answer"
        case .notice: "Notice"
        case .audit:
            "\(entry.label.replacingOccurrences(of: "_", with: " ")) · \(entry.outcome?.rawValue ?? "")"
        }
    }

    private var symbol: String {
        switch entry.kind {
        case .request: "person.fill"
        case .reasoning: "brain"
        case .reply: "text.bubble"
        case .toolCall: "wrench.and.screwdriver"
        case .toolResult: "arrow.turn.down.left"
        case .question: "questionmark.bubble"
        case .answer: "person.fill.checkmark"
        case .notice: "info.circle"
        case .audit: entry.outcome == .denied ? "hand.raised.fill" : "checkmark.shield"
        }
    }
}
