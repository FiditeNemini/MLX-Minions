import MinionsCore
import MinionsEngine
import MinionsPresentation
import SwiftUI

/// Toolsets ▸ Tools (UAT 24 Nov): every tool an agent can call, by grant, with what the model is
/// told, its arguments, and where it runs. Built-in tools are compiled into MLX-Minions, so their
/// description and schema are their whole contract; a published toolset's tools link to its files.
struct ToolsTab: View {
    @Environment(AppModel.self) private var model
    let catalog: ToolCatalog
    /// Opens a toolset's files on the Proposed tab.
    let showToolset: (UUID) -> Void
    @State private var selection: String?

    var body: some View {
        ResizableSplit(key: "tools.listWidth", defaultWidth: 300, range: 240...640) {
            List(selection: $selection) {
                ForEach(catalog.groups) { group in
                    Section {
                        ForEach(group.entries) { entry in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.name).font(.body.monospaced()).lineLimit(1)
                                Text(firstSentence(entry.spec.description))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .tag(entry.id)
                        }
                    } header: {
                        Label(group.title, systemImage: group.symbol)
                    }
                }
            }
            .accessibilityIdentifier("tools.list")
            .tweakTag("toolsets.tools.list")
        } trailing: {

            Group {
                if let entry = catalog.groups.flatMap(\.entries).first(where: { $0.id == selection }) {
                    ToolDetail(entry: entry, showToolset: showToolset).id(entry.id)
                } else {
                    ContentUnavailableView(
                        "Select a Tool",
                        systemImage: "wrench.and.screwdriver",
                        description: Text(
                            "Each tool lists what the model is told, its arguments and where it runs."
                        )
                    )
                }
            }
            .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { if selection == nil { selection = catalog.groups.first?.entries.first?.id } }
        .tweakTag("toolsets.tools")
    }

    private func firstSentence(_ text: String) -> String {
        text.split(separator: ".", maxSplits: 1).first.map { String($0) + "." } ?? text
    }
}

private struct ToolDetail: View {
    let entry: ToolCatalog.Entry
    let showToolset: (UUID) -> Void
    @State private var showSchema = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(entry.name).font(.title2.monospaced().weight(.semibold)).textSelection(.enabled)
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    GridRow {
                        Text("Turned on by").foregroundStyle(.secondary)
                        Text(entry.grant)
                    }
                    GridRow {
                        Text("Runs").foregroundStyle(.secondary)
                        Text(entry.runsIn.title)
                    }
                    if let toolset = entry.toolset {
                        GridRow {
                            Text("From").foregroundStyle(.secondary)
                            HStack {
                                Text("Toolset \(toolset.name) \(toolset.version)")
                                Button("View Source") { showToolset(toolset.id) }
                                    .accessibilityIdentifier("tools.viewSource")
                            }
                        }
                    }
                }
                .tweakTag("toolsets.tools.facts")

                VStack(alignment: .leading, spacing: 4) {
                    Text("What the model is told").font(.headline)
                    Text(entry.spec.description).textSelection(.enabled)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Arguments").font(.headline)
                    if entry.arguments.isEmpty {
                        Text("None.").foregroundStyle(.secondary)
                    } else {
                        Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 8) {
                            GridRow {
                                Text("Name")
                                Text("Type")
                                Text("Required")
                                Text("Meaning")
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            Divider().gridCellUnsizedAxes(.horizontal)
                            ForEach(entry.arguments) { argument in
                                GridRow {
                                    Text(argument.name).font(.body.monospaced())
                                    Text(argument.type).foregroundStyle(.secondary)
                                    Text(argument.required ? "Yes" : "No")
                                    Text(argument.detail)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                    }
                }
                .tweakTag("toolsets.tools.arguments")

                DisclosureGroup("JSON Schema", isExpanded: $showSchema) {
                    VStack(alignment: .trailing, spacing: 6) {
                        Text(entry.prettySchema)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                        Button("Copy Schema") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(entry.prettySchema, forType: .string)
                        }
                    }
                }
                if entry.toolset == nil {
                    Text(
                        "Built into MLX-Minions: the app runs this tool and checks the task's grant first. The description and schema above are exactly what the model sees."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .readingColumn()
        }
    }
}

/// Toolsets ▸ Sandbox (UAT 24 Nov): the sandbox images and their health, and what the toolchain
/// image holds, read on request from a throwaway offline sandbox.
struct SandboxTab: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let session = model.inventory
        // UI pass 5 Dec (user: Toolsets ▸ Sandbox left half the pane empty): image and programs on
        // the left, the long package list in its own column on the right; one column when narrow.
        AdaptiveForm {
            ImageHealthSection()
            Section {
                HStack {
                    Button(session.inventory == nil ? "Inspect Image" : "Inspect Again") {
                        session.take(model)
                    }
                    .disabled(session.working)
                    .accessibilityIdentifier("sandbox.inspect")
                    if session.working { ProgressView().controlSize(.small) }
                    Spacer()
                    if let at = session.takenAt {
                        Text("Read \(at.formatted(date: .omitted, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if let problem = session.problem {
                    Text(problem).font(.callout).foregroundStyle(.orange).fixedSize(
                        horizontal: false,
                        vertical: true
                    )
                }
                if let inventory = session.inventory {
                    if let system = inventory.system { LabeledContent("System", value: system) }
                    ForEach(inventory.programs) { program in
                        LabeledContent {
                            Text(program.version).font(.body.monospaced())
                        } label: {
                            Text(program.name).font(.body.monospaced())
                        }
                    }
                } else if session.problem == nil {
                    Text(
                        "Not read yet. The image is built from Alpine Linux 3.24 with Python 3, Node.js, npm and Git; Inspect Image lists exactly what is installed."
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                // UI pass 5 Dec: modifiers go on the header (on the Section, its header drew centred).
                Group {
                    Text("Programs for run_command")
                }
                .tweakTag("toolsets.sandbox.programs")
            } footer: {
                Text(
                    "Inspect Image starts a throwaway sandbox from the pinned image, made like a task's (offline, read-only, no folders from this Mac), reads the package list and each program's version, and removes it. Needs Apple's container service."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        } trailing: {
            Section {
                if let inventory = session.inventory, !inventory.packages.isEmpty {
                    ForEach(inventory.packages) { package in
                        LabeledContent {
                            Text(package.version).font(.caption.monospaced()).foregroundStyle(.secondary)
                        } label: {
                            Text(package.name).font(.callout.monospaced())
                        }
                    }
                } else {
                    Text("Inspect Image lists every installed package here.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } header: {
                // UI pass 5 Dec: modifiers go on the header (on the Section, its header drew centred).
                Text(
                    "Installed packages"
                        + (session.inventory.map { $0.packages.isEmpty ? "" : " (\($0.packages.count))" }
                            ?? "")
                )
                .tweakTag("toolsets.sandbox.packages")
            }
        }
        .tweakTag("toolsets.sandbox")
    }
}

/// The inventory outlives the tab (like a benchmark run), so leaving and coming back keeps it.
@MainActor @Observable
final class InventorySession {
    private(set) var inventory: SandboxInventory?
    private(set) var problem: String?
    private(set) var working = false
    private(set) var takenAt: Date?

    func take(_ model: AppModel) {
        guard !working else { return }
        working = true
        problem = nil
        Task {
            defer { working = false }
            do {
                inventory = try await SandboxInventory.take(runtime: model.engine.backend.sandbox)
                takenAt = Date()
            } catch {
                problem = AppModel.message(error)
            }
        }
    }
}
