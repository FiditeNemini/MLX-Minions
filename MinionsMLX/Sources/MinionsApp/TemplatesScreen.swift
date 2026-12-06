import MinionsCore
import MinionsEngine
import MinionsPresentation
import SwiftUI

/// p8-templates (RT-019): saved tasks to start again. Start Task opens the composer filled in.
extension AppModel {
    func templates() async -> [TaskTemplate] { (try? await engine.stores.templates.templates()) ?? [] }

    /// Returns nil when saved, else why not.
    func saveTemplate(_ template: TaskTemplate) async -> String? {
        do {
            try await engine.stores.templates.save(template)
            try await engine.stores.audit.append(
                AuditDraft(
                    actor: .user,
                    action: .templateSaved,
                    detail: try AuditDetail(["template": .string(template.id.uuidString)])
                )
            )
            return nil
        } catch {
            return AppModel.message(error)
        }
    }

    func deleteTemplate(_ id: UUID) async {
        do {
            try await engine.stores.templates.delete(id: id)
            try await engine.stores.audit.append(
                AuditDraft(
                    actor: .user,
                    action: .templateDeleted,
                    detail: try AuditDetail(["template": .string(id.uuidString)])
                )
            )
        } catch {
            report(error, doing: "delete the template")
        }
    }

    /// Opens the composer on the Tasks page, filled from `template`.
    func start(_ template: TaskTemplate) {
        templateToStart = template
        screen = .tasks
        composing = true
    }
}

struct TemplatesScreen: View {
    @Environment(AppModel.self) private var model
    @State private var templates: [TaskTemplate] = []
    @State private var selection: UUID?
    @State private var edited: TaskTemplate?
    @State private var problem: String?
    @State private var loaded = false

    var body: some View {
        ResizableSplit(key: "templates.listWidth", defaultWidth: 280, range: 260...560) {
            List(templates, selection: $selection) { template in
                VStack(alignment: .leading, spacing: 2) {
                    Text(template.name).lineLimit(1)
                    Text(model.agents.first { $0.id == template.agentID }?.name ?? "Agent no longer exists")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(height: 36)
                .tag(template.id)
            }
            .overlay {
                if loaded && templates.isEmpty {
                    ContentUnavailableView(
                        "No Templates",
                        systemImage: "square.on.square",
                        description: Text(
                            "Open a task and choose Save as Template… to reuse its request, agent and grants."
                        )
                    )
                }
            }
            .accessibilityIdentifier("templates.list")
            .tweakTag("templates.list")
        } trailing: {

            Group {
                if let edited {
                    // Its own copy, like the schedule editor: binding into the optional trapped
                    // when it became nil during a delete.
                    TemplateEditor(
                        initial: edited,
                        saved: templates.first { $0.id == edited.id },
                        problem: problem,
                        save: { value in
                            problem = await model.saveTemplate(value)
                            await reload()
                        },
                        delete: { id in
                            selection = nil
                            self.edited = nil
                            await model.deleteTemplate(id)
                            await reload()
                        }
                    )
                    .id(edited.id)
                } else {
                    ContentUnavailableView("Select a Template", systemImage: "square.on.square")
                }
            }
            .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: selection) {
            // Only swap in a template that exists; nil comes from an explicit clear below.
            if let selection, let found = templates.first(where: { $0.id == selection }) { edited = found }
            problem = nil
        }
        .task {
            if model.agents.isEmpty { await model.loadAgents() }
            await reload()
        }
        .tweakTag("templates.page")
    }

    private func reload() async {
        templates = await model.templates()
        loaded = true
    }
}

private struct TemplateEditor: View {
    @Environment(AppModel.self) private var model
    @State private var template: TaskTemplate
    @State private var confirmDelete = false
    let saved: TaskTemplate?
    let problem: String?
    let save: (TaskTemplate) async -> Void
    let delete: (UUID) async -> Void

    init(
        initial: TaskTemplate,
        saved: TaskTemplate?,
        problem: String?,
        save: @escaping (TaskTemplate) async -> Void,
        delete: @escaping (UUID) async -> Void
    ) {
        _template = State(initialValue: initial)
        self.saved = saved
        self.problem = problem
        self.save = save
        self.delete = delete
    }

    var body: some View {
        Form {
            TextField("Name", text: $template.name).accessibilityIdentifier("templates.name")
            LabeledContent(
                "Agent",
                value: model.agents.first { $0.id == template.agentID }?.name ?? "No longer exists"
            )
            LabeledContent("Kind of work", value: template.taskType.title)
            LabeledContent(
                "Grants",
                value: template.grants.isEmpty
                    ? "None" : template.grants.map(\.rawValue).sorted().joined(separator: ", ")
            )
            LabeledContent("Folder", value: template.workspacePath ?? "None")
            Section("Request") {
                ResizableTextEditor(text: $template.request, minHeight: 140, identifier: "templates.request")
            }
        }
        .formStyle(.grouped)
        .formColumn()
        // UAT 2 Dec: pinned under the form, so Save and Start stay on a 14-inch screen.
        .pinnedActions {
            Button("Delete…", role: .destructive) { confirmDelete = true }
            if let problem { Text(problem).foregroundStyle(.red).font(.caption).lineLimit(2) }
            Spacer()
            Button("Save") { Task { await save(template) } }
                .disabled(template == saved)
            Button("Start Task…") { model.start(template) }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("templates.start")
        }
        .confirmationDialog("Delete \u{201C}\(template.name)\u{201D}?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { Task { await delete(template.id) } }
        } message: {
            Text("Tasks started from it are kept.")
        }
    }
}

/// Thread ▸ Save as Template…: names the template made from the task.
struct SaveTemplateSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let task: TaskRecord
    @State private var template: TaskTemplate?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Save as Template").font(.headline)
            Text(
                "Keeps this task's request, agent, grants, kind of work and folder, to start again from Templates."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            if let binding = Binding($template) {
                TextField("Name", text: binding.name).textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("templates.save.name")
            }
            if let problem { Text(problem).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    guard let template else { return }
                    Task {
                        problem = await model.saveTemplate(template)
                        if problem == nil { dismiss() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("templates.save.confirm")
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear { template = TaskTemplate.from(task) }
    }
}
