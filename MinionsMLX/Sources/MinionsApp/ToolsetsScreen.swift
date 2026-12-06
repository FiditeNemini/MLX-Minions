import MinionsCore
import MinionsEngine
import MinionsPresentation
import SwiftUI

/// Toolsets: Tools (every tool agents can call), Sandbox (what the image holds) and Proposed
/// (D-043: what agents proposed, read file by file; Approve Build, then Approve Publish).
struct ToolsetsScreen: View {
    enum Tab: String, CaseIterable, Identifiable {
        case tools = "Tools"
        case sandbox = "Sandbox"
        case proposed = "Proposed"
        var id: String { rawValue }
    }

    @Environment(AppModel.self) private var model
    @AppStorage("toolsets.tab") private var tab: Tab = .tools
    @State private var records: [ToolsetRecord] = []
    @State private var selection: UUID?

    var body: some View {
        VStack(spacing: 0) {
            Picker("Show", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(10)
            .accessibilityIdentifier("toolsets.tabs")
            .tweakTag("toolsets.tabs")
            Divider()
            switch tab {
            case .tools:
                ToolsTab(catalog: ToolCatalog(toolsets: records)) { id in
                    selection = id
                    tab = .proposed
                }
            case .sandbox:
                SandboxTab()
            case .proposed:
                ProposedToolsets(records: $records, selection: $selection)
            }
        }
        .task(id: model.statusTick) { records = await model.toolsetRecords() }
        .tweakTag("toolsets.page")
    }
}

/// The toolsets agents proposed (D-043): read file by file; Approve Build, then Approve Publish.
private struct ProposedToolsets: View {
    @Environment(AppModel.self) private var model
    @Binding var records: [ToolsetRecord]
    @Binding var selection: UUID?
    @State private var loaded = false

    var body: some View {
        ResizableSplit(key: "toolsets.listWidth", defaultWidth: 280, range: 260...560) {
            List(records, selection: $selection) { record in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(record.name) \(record.version)").lineLimit(1)
                    Text(record.state.title).font(.caption).foregroundStyle(color(record.state))
                }
                .frame(height: 36)
                .tag(record.id)
            }
            .overlay {
                if loaded && records.isEmpty {
                    ContentUnavailableView(
                        "No Toolsets",
                        systemImage: "shippingbox",
                        description: Text(
                            "When the Toolsmith (or any agent with the Sandbox) proposes tools with propose_toolset, they wait here for your review."
                        )
                    )
                }
            }
            .accessibilityIdentifier("toolsets.list")
            .tweakTag("toolsets.list")
        } trailing: {

            Group {
                if let record = records.first(where: { $0.id == selection }) {
                    ToolsetDetail(record: record) { await reload() }.id(record.id)
                } else {
                    ContentUnavailableView("Select a Toolset", systemImage: "shippingbox")
                }
            }
            .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: model.statusTick) {
            if model.agents.isEmpty { await model.loadAgents() }
            await reload()
        }
        .tweakTag("toolsets.proposed")
    }

    private func reload() async {
        records = await model.toolsetRecords()
        loaded = true
        if selection == nil { selection = records.first?.id }
    }

    private func color(_ state: ToolsetState) -> Color {
        switch state {
        case .published: .green
        case .failed, .rejected: .red
        case .proposed, .built: .orange
        default: .secondary
        }
    }
}

private struct ToolsetDetail: View {
    @Environment(AppModel.self) private var model
    let record: ToolsetRecord
    let changed: () async -> Void
    @State private var file: String = "toolset.json"
    @State private var working: String?
    @State private var outcome: String?
    @State private var confirmPublish = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(record.name) \(record.version)").font(.title2.weight(.semibold))
                Text(record.manifest?.description ?? "").foregroundStyle(.secondary)
                if !record.note.isEmpty { Text("Agent's note: \(record.note)").font(.callout) }
                HStack(spacing: 6) {
                    Text("Proposed by \(model.agents.first { $0.id == record.agentID }?.name ?? "an agent")")
                    Button("from this task") { model.openTask(record.taskID) }.buttonStyle(.inlineLink)
                    Text("· \(record.createdAt.formatted(date: .abbreviated, time: .shortened))")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if let tools = record.manifest?.tools {
                GroupBox("Tools") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(tools, id: \.name) { tool in
                            Text("\(tool.name): \(tool.description)").font(.callout)
                            Text(tool.command.joined(separator: " ")).font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            HStack(alignment: .top, spacing: 8) {
                List(
                    record.files.keys.sorted(),
                    id: \.self,
                    selection: Binding(get: { file }, set: { if let f = $0 { file = f } })
                ) {
                    Text($0).font(.callout.monospaced()).tag($0)
                }
                .frame(width: 200)
                .accessibilityIdentifier("toolsets.files")
                // Wrapped, top-left: a two-axis scroll view centres short content.
                ScrollView(.vertical) {
                    Text(verbatim: record.files[file] ?? "")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                .accessibilityIdentifier("toolsets.fileText")
            }
            .frame(minHeight: 200)
            status
            actions
        }
        .padding(16)
        .confirmationDialog(
            "Publish \(record.name) with \(record.scan?.findings ?? 0) known vulnerabilities?",
            isPresented: $confirmPublish
        ) {
            Button("Publish Anyway", role: .destructive) { run { await model.publishToolset(record.id) } }
        } message: {
            Text(
                (record.scan?.summary ?? "")
                    + ". They are in the image, so every task that uses this toolset runs with them."
            )
        }
    }

    @ViewBuilder private var status: some View {
        if let working {
            HStack {
                ProgressView().controlSize(.small)
                Text(working).font(.callout)
            }
        }
        if let scan = record.scan {
            Label(
                "Trivy: \(scan.summary)",
                systemImage: scan.findings == 0 ? "checkmark.shield.fill" : "exclamationmark.shield.fill"
            )
            .foregroundStyle(scan.findings == 0 ? .green : .orange)
            .font(.callout)
        }
        if let digest = record.digest {
            Text("Image \(record.image ?? "") · \(digest.prefix(19))…").font(.caption.monospaced())
                .foregroundStyle(.secondary)
        }
        if let log = record.log, record.state == .failed {
            DisclosureGroup("Why the build failed") {
                ScrollView { Text(verbatim: log).font(.caption.monospaced()).textSelection(.enabled) }.frame(
                    maxHeight: 120
                )
            }
        }
        if let outcome { Text(outcome).font(.callout).accessibilityIdentifier("toolsets.outcome") }
    }

    @ViewBuilder private var actions: some View {
        HStack {
            Text(record.state.title).font(.callout.weight(.medium))
            Spacer()
            switch record.state {
            case .proposed, .failed:
                Button("Reject", role: .destructive) { run { await model.rejectToolset(record.id) } }
                Button("Approve Build") {
                    run(status: "Building the image and scanning it; the first build can take a few minutes…")
                    {
                        await model.buildToolset(record.id)
                    }
                }
                .buttonStyle(.borderedProminent)
                .help(
                    "Build a sandbox image with these files and the MCP server, then scan it with Trivy. Nothing is published yet."
                )
                .accessibilityIdentifier("toolsets.approveBuild")
            case .built:
                Button("Reject", role: .destructive) { run { await model.rejectToolset(record.id) } }
                Button("Approve Publish") {
                    if (record.scan?.findings ?? 0) > 0 {
                        confirmPublish = true
                    } else {
                        run { await model.publishToolset(record.id) }
                    }
                }
                .buttonStyle(.borderedProminent)
                .help("Let agents that name this toolset run with it (Agents ▸ Toolset).")
                .accessibilityIdentifier("toolsets.approvePublish")
            default:
                EmptyView()
            }
        }
        .disabled(working != nil)
    }

    private func run(status: String = "Working…", _ action: @escaping () async -> String) {
        working = status
        Task {
            outcome = await action()
            working = nil
            await changed()
        }
    }
}
