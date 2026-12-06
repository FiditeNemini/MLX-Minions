import AppKit
import MinionsCore
import MinionsEngine
import MinionsPresentation
import SwiftUI

// p6-pages: Artifacts (RT-016), Messages (RT-015), Audit (ST-007). The rows come from
// MinionsPresentation (`ArtifactList`, `MessageList`, `AuditPage`); these views lay them out.

// MARK: - Artifacts

struct ArtifactsScreen: View {
    @Environment(AppModel.self) private var model
    @State private var records: [ArtifactRecord] = []
    @State private var query = ""
    @State private var loaded = false

    var body: some View {
        @Bindable var model = model
        let rows = ArtifactList.filter(ArtifactList.rows(records, model.pageNames), query: query)
        ResizableSplit(key: "artifacts.listWidth", defaultWidth: 300, range: 240...640) {
            VStack(spacing: 0) {
                TextField("Search name, agent or task", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .padding(10)
                    .accessibilityIdentifier("artifacts.search")
                    .tweakTag("artifacts.list.search")
                List(rows, selection: $model.selectedArtifactID) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.name).lineLimit(1)
                        Text("\(row.kind) · \(row.size) · \(row.agent)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(height: 36)
                    .tag(row.id)
                }
                .overlay {
                    if loaded && rows.isEmpty {
                        ContentUnavailableView(
                            query.isEmpty ? "No Artifacts" : "No Matches",
                            systemImage: "doc.on.doc",
                            description: Text(
                                query.isEmpty
                                    ? "Files agents save with save_artifact appear here."
                                    : "Nothing matches \u{201C}\(query)\u{201D}."
                            )
                        )
                    }
                }
                .accessibilityIdentifier("artifacts.list")
                .tweakTag("artifacts.list.rows")
            }
        } trailing: {

            Group {
                if let id = model.selectedArtifactID,
                    let row = rows.first(where: { $0.id == id })
                        ?? ArtifactList.rows(records, model.pageNames).first(where: { $0.id == id })
                {
                    ArtifactDetail(row: row).id(row.id)
                } else {
                    ContentUnavailableView("Select an Artifact", systemImage: "doc.text.magnifyingglass")
                }
            }
            .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: model.statusTick) {
            if model.agents.isEmpty { await model.loadAgents() }
            records = await model.recentArtifacts()
            loaded = true
        }
        .tweakTag("artifacts.page")
    }
}

private struct ArtifactDetail: View {
    @Environment(AppModel.self) private var model
    let row: ArtifactRow
    @State private var preview: ArtifactPreview?
    @State private var problem: String?
    @State private var outcome: String?
    @State private var staging = false
    @AppStorage("format.plain") private var plain = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(row.name).font(.title2.weight(.semibold)).textSelection(.enabled)
                    .tweakTag("artifacts.detail.name")
                Text(
                    "\(row.kind) · \(row.size) · \(row.mediaType) · saved by \(row.agent), \(row.createdAt.formatted(.relative(presentation: .named)))"
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Button(row.task) { model.openTask(row.taskID) }
                        .buttonStyle(.inlineLink)
                        .help("Open the task that saved it")
                    Text("·").foregroundStyle(.secondary)
                    Label("SHA-256 \(row.sha256.prefix(12))…", systemImage: "checkmark.seal")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .help("Checked against the recorded hash each time it is read")
                }
                HStack {
                    Button("Save As…", systemImage: "square.and.arrow.down") { saveAs() }
                        .accessibilityIdentifier("artifacts.saveAs")
                    Button("Stage for Review…", systemImage: "tray.and.arrow.down") { staging = true }
                        .accessibilityIdentifier("artifacts.stage")
                        .help("Add it to the task's changes, to apply to your folder after review")
                    Spacer()
                    if case .markdown = preview { FormatToggle(plain: $plain).frame(width: 200) }
                }
                .padding(.top, 4)
                .tweakTag("artifacts.detail.actions")
                if let outcome {
                    Text(outcome).font(.callout).foregroundStyle(.secondary)
                        .accessibilityIdentifier("artifacts.outcome")
                }
            }
            .padding(16)
            Divider()
            ScrollView {
                Group {
                    switch preview {
                    case .markdown(let text): SafeMarkdownView(text: text, plain: plain)
                    case .text(let text):
                        Text(verbatim: text).font(.body.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    case .binary(let bytes):
                        Text(
                            "Not a text file (\(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))). Use Save As… to open it in another app."
                        )
                        .foregroundStyle(.secondary)
                    case .tooLarge(let bytes):
                        Text(
                            "Too large to preview (\(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))). Use Save As…."
                        )
                        .foregroundStyle(.secondary)
                    case nil:
                        if let problem {
                            Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(
                                .orange
                            )
                        } else {
                            ProgressView()
                        }
                    }
                }
                .padding(16)
            }
            .accessibilityIdentifier("artifacts.preview")
            .tweakTag("artifacts.detail.preview")
        }
        .task {
            do {
                let data = try await model.artifactContent(row.id)
                preview = ArtifactPreview.make(data, name: row.name, mediaType: row.mediaType)
            } catch {
                problem = AppModel.message(error)
            }
        }
        .sheet(isPresented: $staging) {
            StageSheet(row: row) { message in outcome = message }
        }
    }

    private func saveAs() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = row.name
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { outcome = await model.saveArtifact(row.id, to: url) }
    }
}

private struct StageSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let row: ArtifactRow
    let done: (String) -> Void
    @State private var path = ""
    @State private var problem: String?
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Stage \u{201C}\(row.name)\u{201D} for Review").font(.headline)
            Text(
                "The file is added to the changes of \u{201C}\(row.task)\u{201D}. Nothing reaches your folder until you review and apply it there. The task must be finished and must have run in a sandbox."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            TextField("Path in the workspace", text: $path, prompt: Text("docs/notes.md"))
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("artifacts.stage.path")
            if let problem {
                Text(problem).font(.callout).foregroundStyle(.red)
                    .accessibilityIdentifier("artifacts.stage.problem")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Stage") {
                    working = true
                    Task {
                        let result = await model.stageArtifact(
                            row.id,
                            as: path.trimmingCharacters(in: .whitespaces)
                        )
                        working = false
                        if result.ok {
                            done(result.message)
                            dismiss()
                        } else {
                            problem = result.message
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(working || path.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityIdentifier("artifacts.stage.confirm")
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear { path = ArtifactList.suggestedPath(for: row.name) }
        .tweakTag("artifacts.stage.sheet")
    }
}

// MARK: - Messages

struct MessagesScreen: View {
    @Environment(AppModel.self) private var model
    @State private var messages: [AgentMessage] = []
    @State private var artifactNames: [UUID: String] = [:]
    @State private var agent: UUID?
    @State private var loaded = false
    @AppStorage("format.plain") private var plain = false

    var body: some View {
        let rows = MessageList.filter(
            MessageList.rows(messages, model.pageNames, artifacts: artifactNames),
            agent: agent
        )
        VStack(spacing: 0) {
            HStack {
                Picker("Agent", selection: $agent) {
                    Text("All agents").tag(UUID?.none)
                    ForEach(model.agents) { agent in Text(agent.name).tag(UUID?.some(agent.id)) }
                }
                .frame(maxWidth: 260)
                .accessibilityIdentifier("messages.agentFilter")
                Spacer()
                FormatToggle(plain: $plain).frame(width: 200)
            }
            .padding(12)
            .tweakTag("messages.filter")
            Divider()
            List(rows) { row in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("\(row.from) → \(row.to)").font(.headline)
                        Spacer()
                        Text(row.createdAt.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    SafeMarkdownView(text: row.text, plain: plain)
                    HStack(spacing: 8) {
                        Button("From: \(row.task)") { model.openTask(row.taskID) }
                            .buttonStyle(.inlineLink)
                            .font(.caption)
                        ForEach(Array(zip(row.attachments.indices, row.attachments)), id: \.0) {
                            index,
                            name in
                            let id = messages.first(where: { $0.id == row.id })?.artifactIDs[index]
                            Button(name, systemImage: "paperclip") { if let id { model.openArtifact(id) } }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(artifactNames[id ?? UUID()] == nil)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .overlay {
                if loaded && rows.isEmpty {
                    ContentUnavailableView(
                        "No Messages",
                        systemImage: "bubble.left.and.bubble.right",
                        description: Text(
                            "Messages agents send each other with message_teammate appear here."
                        )
                    )
                }
            }
            .accessibilityIdentifier("messages.list")
            .tweakTag("messages.list.rows")
        }
        .task(id: model.statusTick) {
            if model.agents.isEmpty { await model.loadAgents() }
            messages = await model.recentMessages()
            let artifacts = await model.recentArtifacts()
            artifactNames = Dictionary(artifacts.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
            loaded = true
        }
        .tweakTag("messages.page")
    }
}

// MARK: - Audit

struct AuditScreen: View {
    @Environment(AppModel.self) private var model
    @State private var draft = AuditFilterDraft()
    @State private var entries: [AuditEntry] = []
    @State private var hasMore = false
    @State private var verification: (intact: Bool, text: String)?
    @State private var verifying = false
    @State private var exportOutcome: String?
    /// BUG-10c: the selected entry's whole detail shows under the table (the column truncates).
    @State private var selected: Int64?

    var body: some View {
        let rows = AuditPage.rows(entries, model.pageNames)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("Action", selection: $draft.action) {
                    Text("All actions").tag(AuditAction?.none)
                    ForEach(AuditAction.allCases, id: \.self) { action in
                        Text(AuditPage.title(action)).tag(AuditAction?.some(action))
                    }
                }
                .frame(maxWidth: 240)
                .accessibilityIdentifier("audit.filter.action")
                Picker("Outcome", selection: $draft.outcome) {
                    Text("All").tag(AuditOutcome?.none)
                    Text("OK").tag(AuditOutcome?.some(.ok))
                    Text("Error").tag(AuditOutcome?.some(.error))
                    Text("Denied").tag(AuditOutcome?.some(.denied))
                }
                .frame(maxWidth: 180)
                .accessibilityIdentifier("audit.filter.outcome")
                if let task = draft.taskID {
                    Button("Task: \(model.pageNames.task(task))", systemImage: "xmark.circle.fill") {
                        draft.taskID = nil
                    }
                    .help("Show every task again")
                    .lineLimit(1)
                }
                Spacer()
            }
            .padding(12)
            .tweakTag("audit.filters")
            if let verification {
                Label(
                    verification.text,
                    systemImage: verification.intact ? "checkmark.seal.fill" : "xmark.octagon.fill"
                )
                .foregroundStyle(verification.intact ? Color.green : Color.red)
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                .accessibilityIdentifier("audit.verification")
                .tweakTag("audit.verification")
            }
            if let exportOutcome {
                Text(exportOutcome).font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }
            Divider()
            Table(rows, selection: $selected) {
                TableColumn("#") { row in Text(String(row.id)).monospacedDigit().foregroundStyle(.secondary) }
                    .width(min: 36, ideal: 48, max: 70)
                TableColumn("Time") { row in Text(row.time.formatted(date: .abbreviated, time: .standard)) }
                    .width(min: 120, ideal: 160)
                TableColumn("Who") { row in Text(row.actor) }.width(min: 60, ideal: 90)
                TableColumn("Action") { row in Text(row.action) }.width(min: 90, ideal: 130)
                TableColumn("Outcome") { row in OutcomeBadge(outcome: row.outcome) }.width(min: 60, ideal: 70)
                TableColumn("Task") { row in
                    if let id = row.taskID, let title = row.task {
                        Button {
                            model.openTask(id)
                        } label: {
                            Text(title).lineLimit(1).truncationMode(.tail)
                        }
                        .buttonStyle(.inlineLink)
                        .help(title)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .width(min: 100, ideal: 200)
                TableColumn("Detail") { row in Text(row.detail).lineLimit(1).help(row.detail) }
            }
            .overlay {
                if rows.isEmpty {
                    ContentUnavailableView(
                        draft == AuditFilterDraft() ? "No Audit Entries" : "No Matching Entries",
                        systemImage: "checkmark.shield",
                        description: Text(
                            draft == AuditFilterDraft()
                                ? "Every action an agent takes is recorded here."
                                : "Nothing matches these filters."
                        )
                    )
                }
            }
            .accessibilityIdentifier("audit.table")
            .tweakTag("audit.table")
            if let row = rows.first(where: { $0.id == selected }) {
                Divider()
                Text("#\(row.id) · \(row.action) · \(row.detail.isEmpty ? "no detail" : row.detail)")
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .lineLimit(1...6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .accessibilityIdentifier("audit.selectedDetail")
                    .tweakTag("audit.selectedDetail")
            }
            if hasMore {
                // UI pass 5 Dec: in the same bottom bar as the list pages.
                ActionBar {
                    Button("Load Older", systemImage: "clock.arrow.circlepath") {
                        Task { await load(append: true) }
                    }
                    .accessibilityIdentifier("audit.loadOlder")
                    Spacer()
                }
            }
        }
        .onAppear {
            if let task = model.auditTaskFilter {
                draft.taskID = task
                model.auditTaskFilter = nil
            }
        }
        .toolbar {
            ToolbarItemGroup {
                Button("Export…", systemImage: "square.and.arrow.up") { export() }
                    .help("Save the audit log as JSON Lines")
                    .accessibilityIdentifier("audit.export")
                Button("Verify Chain", systemImage: "checkmark.shield") {
                    verifying = true
                    Task {
                        verification = await model.verifyAudit()
                        verifying = false
                    }
                }
                .help("Check that no entry was changed or removed")
                .disabled(verifying)
                .accessibilityIdentifier("audit.verify")
            }
        }
        .task(id: draft) { await load(append: false) }
        .task(id: model.statusTick) {
            if model.agents.isEmpty { await model.loadAgents() }
            // Keeps older pages the user loaded; new entries show on the next filter change.
            if entries.count <= AuditPage.pageSize { await load(append: false) }
        }
        .tweakTag("audit.page")
    }

    private func load(append: Bool) async {
        let before = append ? AuditPage.before(shown: entries.map(\.sequence)) : nil
        let page = await model.auditEntries(draft.filter, before: before)
        entries = append ? entries + page : page
        hasMore = page.count == AuditPage.pageSize
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "mlx-minions-audit.jsonl"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { exportOutcome = await model.exportAudit(to: url) }
    }
}

private struct OutcomeBadge: View {
    let outcome: AuditOutcome

    var body: some View {
        let (text, color): (String, Color) =
            switch outcome {
            case .ok: ("OK", .green)
            case .error: ("Error", .orange)
            case .denied: ("Denied", .red)
            }
        Text(text)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }
}
