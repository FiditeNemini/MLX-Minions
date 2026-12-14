import AppKit
import MinionsCore
import MinionsEngine
import MinionsPresentation
import SwiftUI

/// p8-skills (RT-018, BL-004, D-047): the skills repository. A skill is instructions plus text
/// files; agents are assigned skills in their editor. Imports open in the editor unsaved, so the
/// user reads a skill before it's kept.
extension AppModel {
    func skills() async -> [Skill] { (try? await engine.stores.skills.skills()) ?? [] }

    func skillVersions(_ name: String) async -> [Skill] {
        (try? await engine.stores.skills.versions(name: name)) ?? []
    }

    /// The stored version, or why not.
    func saveSkill(_ draft: SkillDraft) async -> Result<Skill, SkillError> {
        do {
            let before = try await engine.stores.skills.skill(name: draft.normalised.name)
            let skill = try await engine.stores.skills.save(draft)
            if skill != before {
                try await engine.stores.audit.append(
                    AuditDraft(
                        actor: .user,
                        action: .skillSaved,
                        detail: try AuditDetail([
                            "skill": .string(skill.name), "version": .int(Int64(skill.version)),
                        ])
                    )
                )
            }
            return .success(skill)
        } catch let error as SkillError {
            return .failure(error)
        } catch {
            return .failure(.invalid(AppModel.message(error)))
        }
    }

    /// Nil when deleted, else why not (agents still use it).
    func deleteSkill(_ name: String) async -> String? {
        do {
            try await engine.stores.skills.delete(name: name)
            try await engine.stores.audit.append(
                AuditDraft(
                    actor: .user,
                    action: .skillDeleted,
                    detail: try AuditDetail(["skill": .string(name)])
                )
            )
            return nil
        } catch {
            return AppModel.message(error)
        }
    }

    /// Asks for a folder and reads it as a skill draft (not saved).
    func chooseSkillFolder() -> Result<SkillDraft, SkillError>? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Import"
        panel.message = "Choose a skill folder (one with a SKILL.md). Its text is read; nothing in it is run."
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            return .success(try SkillFolder.read(url))
        } catch let error as SkillError {
            return .failure(error)
        } catch {
            return .failure(.invalid(AppModel.message(error)))
        }
    }

    /// Asks where, then writes `<folder>/<name>/SKILL.md` and the resources. Nil when written.
    func exportSkill(_ skill: Skill) async -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export Here"
        panel.message = "Choose where to put the \(skill.name) folder."
        guard panel.runModal() == .OK, let parent = panel.url else { return nil }
        do {
            let folder = try SkillFolder.write(skill.draft, into: parent)
            try await engine.stores.audit.append(
                AuditDraft(
                    actor: .user,
                    action: .skillExported,
                    detail: try AuditDetail([
                        "skill": .string(skill.name), "version": .int(Int64(skill.version)),
                    ])
                )
            )
            NSWorkspace.shared.activateFileViewerSelecting([folder])
            return nil
        } catch {
            return AppModel.message(error)
        }
    }

    /// The wizard: the local model drafts a skill's text. No tools; nothing is saved.
    func draftSkill(purpose: String, current: SkillDraft?) async throws -> SkillDraft {
        let request = GenerationRequest(
            messages: SkillWizard.messages(purpose: purpose, current: current),
            maxTokens: SkillWizard.maxTokens
        )
        var text = ""
        for try await event in engine.backend.model.generate(request) {
            if case .text(let piece) = event { text += piece }
        }
        return try SkillWizard.parse(text, keeping: current)
    }
}

/// What the editor is open on: a fresh id each time, so its state is rebuilt.
private struct SkillEditing: Identifiable {
    let id = UUID()
    var draft: SkillDraft
}

struct SkillsScreen: View {
    @Environment(AppModel.self) private var model
    @State private var skills: [Skill] = []
    @State private var selection: String?
    @State private var editing: SkillEditing?
    @State private var problem: String?
    @State private var loaded = false

    var body: some View {
        ResizableSplit(key: "skills.listWidth", defaultWidth: 280, range: 260...560) {
            VStack(spacing: 0) {
                List(skills, selection: $selection) { skill in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(skill.name).lineLimit(1)
                        Text(skill.description).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36, alignment: .leading)
                    .tag(skill.name)
                }
                .overlay {
                    if loaded && skills.isEmpty {
                        ContentUnavailableView(
                            "No Skills",
                            systemImage: "wand.and.stars",
                            description: Text(
                                "A skill is guidance an agent follows: a method, a checklist, a house style. Make one, draft one with the model, or import a folder with a SKILL.md."
                            )
                        )
                    }
                }
                .accessibilityIdentifier("skills.list")
                .tweakTag("skills.list")
                ActionBar {
                    Button("New Skill", systemImage: "plus") {
                        open(SkillDraft(name: "", description: "", instructions: ""))
                    }
                    .accessibilityIdentifier("skills.new")
                    Button("Import…", systemImage: "square.and.arrow.down") { importFolder() }
                        .accessibilityIdentifier("skills.import")
                    Spacer()
                }
                .tweakTag("skills.list.actions")
            }
        } trailing: {

            Group {
                if let editing {
                    SkillEditor(
                        initial: editing.draft,
                        saved: skills.first { $0.name == editing.draft.name },
                        users: { name in model.agents.filter { $0.skills.contains(name) }.map(\.name) },
                        problem: $problem,
                        onSave: { skill in
                            await reload()
                            selection = skill.name
                            self.editing = SkillEditing(draft: skill.draft)
                        },
                        deleted: {
                            selection = nil
                            self.editing = nil
                            await reload()
                        }
                    )
                    .id(editing.id)
                } else {
                    ContentUnavailableView("Select a Skill", systemImage: "wand.and.stars")
                }
            }
            .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: selection) {
            guard let selection, let found = skills.first(where: { $0.name == selection }),
                editing?.draft.name != selection || editing?.draft != found.draft
            else { return }
            open(found.draft)
        }
        .task {
            if model.agents.isEmpty { await model.loadAgents() }
            await reload()
        }
        .onChange(of: model.statusTick) { Task { await reload() } }
        .tweakTag("skills.page")
    }

    private func open(_ draft: SkillDraft) {
        problem = nil
        editing = SkillEditing(draft: draft)
    }

    private func importFolder() {
        switch model.chooseSkillFolder() {
        case .success(let draft)?:
            selection = nil
            open(draft)
            problem =
                skills.contains { $0.name == draft.name }
                ? "Imported, not saved. Saving makes a new version of the existing \(draft.name)."
                : "Imported, not saved yet."
        case .failure(let error)?:
            problem = error.localizedDescription
        case nil:
            break
        }
    }

    private func reload() async {
        skills = await model.skills()
        loaded = true
    }
}

private struct SkillEditor: View {
    @Environment(AppModel.self) private var model
    @State private var draft: SkillDraft
    @State private var versions: [Skill] = []
    @State private var confirmDelete = false
    @State private var wizard = false
    @FocusState private var nameFocused: Bool
    let saved: Skill?
    let users: (String) -> [String]
    @Binding var problem: String?
    let savedAction: (Skill) async -> Void
    let deleted: () async -> Void

    init(
        initial: SkillDraft,
        saved: Skill?,
        users: @escaping (String) -> [String],
        problem: Binding<String?>,
        onSave savedAction: @escaping (Skill) async -> Void,
        deleted: @escaping () async -> Void
    ) {
        _draft = State(initialValue: initial)
        self.saved = saved
        self.users = users
        _problem = problem
        self.savedAction = savedAction
        self.deleted = deleted
    }

    private var isNew: Bool { saved == nil }
    private var isChanged: Bool { saved?.draft != draft.normalised }

    var body: some View {
        // UAT 26 Nov: name and files on the left, instructions on the right in a wide pane.
        AdaptiveForm {
            Section {
                if isNew {
                    TextField("Name", text: $draft.name, prompt: Text("e.g. release-notes"))
                        .accessibilityIdentifier("skills.editor.name")
                        .focused($nameFocused)
                        .task {
                            // As in the agent editor: the field is placed after this runs.
                            try? await Task.sleep(for: .milliseconds(150))
                            if draft.name.isEmpty { nameFocused = true }
                        }
                } else {
                    LabeledContent("Name", value: draft.name)
                }
                if let saved {
                    LabeledContent("Version", value: "\(saved.version)")
                    let agents = users(saved.name)
                    LabeledContent(
                        "Used by",
                        value: agents.isEmpty ? "No agents" : agents.joined(separator: ", ")
                    )
                }
                TextField(
                    "Description",
                    text: $draft.description,
                    prompt: Text("What it's for and when it applies"),
                    axis: .vertical
                )
                .lineLimit(2...4)
                .accessibilityIdentifier("skills.editor.description")
            } footer: {
                // UI pass 5 Dec: modifiers go on the footer (on the Section, it lost its grouping).
                Group {
                    Text(
                        "Lower-case letters, digits and dashes. Skills are guidance only: they grant no tools or access."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .tweakTag("skills.editor.identity")
            }
            Section {
                if draft.resources.isEmpty {
                    Text("None. Import a folder to bring its text files along.").foregroundStyle(.secondary)
                }
                ForEach(draft.resources.keys.sorted(), id: \.self) { path in
                    HStack {
                        Label(path, systemImage: "doc.text").lineLimit(1)
                        Spacer()
                        Text(
                            ByteCountFormatter.string(
                                fromByteCount: Int64(draft.resources[path]?.utf8.count ?? 0),
                                countStyle: .file
                            )
                        )
                        .foregroundStyle(.secondary)
                        Button("Remove", systemImage: "minus.circle") { draft.resources[path] = nil }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help("Remove \(path)")
                    }
                }
            } header: {
                // UI pass 5 Dec: modifiers go on the header (on the Section, its header drew centred).
                Group {
                    Text("Files")
                }
                .tweakTag("skills.editor.files")
            } footer: {
                Text("Text the agent can read with read_skill_resource. Nothing here is ever run.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if versions.count > 1 {
                Section {
                    ForEach(versions) { version in
                        HStack {
                            Text("Version \(version.version)")
                            Text(version.createdAt.formatted(date: .abbreviated, time: .shortened))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if version.version != saved?.version {
                                Button("Open") {
                                    draft = version.draft
                                    problem =
                                        "Version \(version.version) opened. Save to make it the current version."
                                }
                            }
                        }
                    }
                } header: {
                    // UI pass 5 Dec: modifiers go on the header (on the Section, its header drew centred).
                    Text("History")
                        .tweakTag("skills.editor.history")
                }
            }
        } trailing: {
            Section {
                ResizableTextEditor(
                    text: $draft.instructions,
                    minHeight: 200,
                    maxHeight: 600,
                    identifier: "skills.editor.instructions"
                )
                .font(.body.monospaced())
                Button("Draft with the Model…", systemImage: "wand.and.stars") { wizard = true }
                    .accessibilityIdentifier("skills.editor.wizard")
            } header: {
                // UI pass 5 Dec: modifiers go on the header (on the Section, its header drew centred).
                Text("Instructions")
                    .tweakTag("skills.editor.instructions")
            }
        } actions: {
            // UAT 2 Dec: pinned under the form, so Save stays on a 14-inch screen.
            if let saved {
                Button("Delete…", role: .destructive) { confirmDelete = true }
                    .accessibilityIdentifier("skills.editor.delete")
                Button("Export…") {
                    Task { if let why = await model.exportSkill(saved) { problem = why } }
                }
                .disabled(isChanged)
                .accessibilityIdentifier("skills.editor.export")
            }
            if let problem {
                Text(problem).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            } else if isChanged, let first = draft.problems.first {
                Text(first).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            Button("Save") {
                Task {
                    switch await model.saveSkill(draft) {
                    case .success(let skill):
                        problem = nil
                        await savedAction(skill)
                    case .failure(let error):
                        problem = error.localizedDescription
                    }
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut("s", modifiers: .command)
            .disabled(!isChanged || !draft.problems.isEmpty)
            .accessibilityIdentifier("skills.editor.save")
        }
        .task(id: saved?.version) {
            versions = if let saved { await model.skillVersions(saved.name) } else { [] }
        }
        .sheet(isPresented: $wizard) {
            SkillWizardSheet(current: isNew && draft.instructions.isEmpty ? nil : draft) { result in
                // The name of a saved skill is its identity: the wizard can't rename it.
                let name = isNew ? result.name : draft.name
                draft = result
                draft.name = name
            }
            .environment(model)
        }
        .confirmationDialog("Delete \(draft.name)?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                Task {
                    if let why = await model.deleteSkill(draft.name) {
                        problem = why
                    } else {
                        await deleted()
                    }
                }
            }
        } message: {
            Text("Its versions stay in the history. A skill that agents use can't be deleted.")
        }
        .tweakTag("skills.editor")
    }
}

/// Describe the skill; the local model drafts its name, description and instructions. The draft
/// goes into the editor; nothing is saved until Save.
private struct SkillWizardSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let current: SkillDraft?
    let use: (SkillDraft) -> Void
    @State private var purpose = ""
    @State private var result: SkillDraft?
    @State private var problem: String?
    @State private var drafting: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(current == nil ? "Draft a Skill" : "Revise \(current?.name ?? "")").font(
                .title2.weight(.semibold)
            )
            Text(
                current == nil
                    ? "Describe the method, checklist or style. The model on this Mac drafts the skill."
                    : "Say what to change. The model revises the current skill."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            ResizableTextEditor(text: $purpose, minHeight: 80)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                .accessibilityIdentifier("skills.wizard.purpose")
            if let result {
                GroupBox {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(result.name).font(.headline)
                        Text(result.description).font(.callout).foregroundStyle(.secondary)
                        ScrollView {
                            Text(result.instructions).font(.callout).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 200)
                    }
                }
                .accessibilityIdentifier("skills.wizard.result")
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(
                    .secondary
                )
            }
            HStack {
                if drafting != nil {
                    ProgressView().controlSize(.small)
                    Text("Drafting…").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", role: .cancel) {
                    drafting?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(result == nil ? "Draft" : "Draft Again") { draft() }
                    .disabled(
                        purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || drafting != nil
                    )
                    .accessibilityIdentifier("skills.wizard.draft")
                Button("Use This") {
                    if let result { use(result) }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(result == nil)
                .accessibilityIdentifier("skills.wizard.use")
            }
        }
        .padding(20)
        .frame(width: 560)
        .tweakTag("skills.wizard")
    }

    private func draft() {
        problem = nil
        drafting = Task {
            do {
                result = try await model.draftSkill(purpose: purpose, current: current)
            } catch is CancellationError {
            } catch {
                problem = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            }
            drafting = nil
        }
    }
}
