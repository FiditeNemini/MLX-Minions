import MinionsCore
import MinionsEngine
import MinionsPresentation
import MinionsStore
import SwiftUI

/// p9-import (OP-010, D-051): Backup page ▸ Import from Minions, and the imported history.
extension AppModel {
    /// Reads Minions' data (from a copy) and imports it; returns the report or why not.
    func importFromMinions() async -> Result<MinionsImportReport, Error> {
        do {
            let source = try await Task.detached { try MinionsSourceReader.read() }.value
            let report = try await MinionsImport.run(source, into: engine.stores)
            try await engine.stores.audit.append(
                AuditDraft(
                    actor: .user,
                    action: .minionsImported,
                    detail: try AuditDetail([
                        "agents": .int(Int64(report.agents)), "templates": .int(Int64(report.templates)),
                        "schedules": .int(Int64(report.schedules)), "tasks": .int(Int64(report.tasks)),
                    ])
                )
            )
            await loadAgents()
            schedulesRevision += 1
            return .success(report)
        } catch {
            return .failure(error)
        }
    }

    func importedHistory() async -> [ImportedTask] {
        (try? await engine.stores.history.importedTasks()) ?? []
    }
}

struct MinionsImportSection: View {
    @Environment(AppModel.self) private var model
    @State private var working = false
    @State private var report: MinionsImportReport?
    @State private var problem: String?
    @State private var confirming = false
    @State private var showingHistory = false

    /// The section's rows; `BackupScreen` puts them in its own `Section`, because a `Section`
    /// inside a custom view drew its header centred inside the card (UI pass 5 Dec).
    var body: some View {
        Group {
            Text(
                "Brings your agents, templates, schedules and finished tasks across from Minions on this Mac. Quit Minions first. Its data is read from a copy and never changed. Imported agents may be given nothing until you choose on the Agents page, schedules arrive paused, and finished tasks are kept to read (nothing is run again). Running it again adds only what is new."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Import from Minions…", systemImage: "square.and.arrow.down.on.square") {
                    confirming = true
                }
                .disabled(working)
                .accessibilityIdentifier("backup.importMinions")
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Imported Tasks…") { showingHistory = true }
                    .accessibilityIdentifier("backup.importedTasks")
            }
            if let report {
                VStack(alignment: .leading, spacing: 4) {
                    Text(report.summary).font(.callout)
                    ForEach(report.notes, id: \.self) { note in
                        Text("• " + note).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityIdentifier("backup.importReport")
            }
            if let problem { Text(problem).font(.callout).foregroundStyle(.red) }
        }
        .confirmationDialog("Import from Minions?", isPresented: $confirming) {
            Button("Import") { run() }
        } message: {
            Text("Quit Minions first, so its latest changes are on disk.")
        }
        .sheet(isPresented: $showingHistory) { ImportedTasksSheet().environment(model) }
        .tweakTag("backup.import")
    }

    private func run() {
        working = true
        problem = nil
        Task {
            switch await model.importFromMinions() {
            case .success(let made): report = made
            case .failure(let error): problem = AppModel.message(error)
            }
            working = false
        }
    }
}

/// The finished Minions tasks, read-only.
private struct ImportedTasksSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var tasks: [ImportedTask] = []
    @State private var selection: String?
    @State private var loaded = false

    var body: some View {
        VStack(spacing: 0) {
            HSplitView {
                List(tasks, selection: $selection) { task in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(task.title).lineLimit(1)
                        Text(
                            "\(task.status.capitalized) · \(task.agentName ?? "no agent") · \(task.createdAt.formatted(date: .abbreviated, time: .omitted))"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36, alignment: .leading)
                    .tag(task.id)
                }
                .overlay {
                    if loaded && tasks.isEmpty {
                        ContentUnavailableView("Nothing Imported", systemImage: "tray")
                    }
                }
                .frame(minWidth: 240, idealWidth: 280)
                ScrollView {
                    if let task = tasks.first(where: { $0.id == selection }) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(task.title).font(.title3.weight(.semibold))
                            Text("Request").font(.headline)
                            Text(task.prompt).textSelection(.enabled)
                            Text("Result").font(.headline)
                            SafeMarkdownView(text: task.output.isEmpty ? "(no output)" : task.output)
                            if let error = task.error {
                                Text("Error").font(.headline)
                                Text(error).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ContentUnavailableView("Select a Task", systemImage: "doc.text")
                    }
                }
                .frame(minWidth: 360)
            }
            Divider()
            HStack {
                Text("\(tasks.count) imported from Minions").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(10)
        }
        .frame(width: 820, height: 520)
        .task {
            tasks = await model.importedHistory()
            loaded = true
        }
        .tweakTag("backup.importedTasks")
    }
}
