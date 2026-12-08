import MinionsCore
import MinionsEngine
import MinionsPresentation
import SwiftUI

/// Settings ▸ Models (RT-007, D-036): every model in the models folder, the default, when idle
/// models unload, and the model profiles (how a model is driven per kind of work), versioned.
struct ModelsSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var selected: String?
    @State private var taskType: TaskType = .general
    @State private var draft = ProfileDraft()
    @State private var problem: String?
    @State private var saved: String?
    @State private var pickingModel = false
    /// D-101: Add External Engine…
    @State private var addingEngine = false
    @State private var addProblem: String?

    var body: some View {
        @Bindable var model = model
        let rows = model.installedModels.map { ModelRow($0, defaultID: model.defaultModelID) }
        Form {
            Section {
                if rows.isEmpty {
                    Text(
                        "No model is installed. Download one in Setup, or click Add Model… and choose an MLX model folder."
                    )
                    .foregroundStyle(.secondary)
                }
                ForEach(rows) { row in
                    HStack {
                        // Selecting a row shows its profiles; Make Default is its own button.
                        Button {
                            select(row.id)
                        } label: {
                            HStack {
                                Image(systemName: selected == row.id ? "largecircle.fill.circle" : "circle")
                                    .foregroundStyle(.tint)
                                VStack(alignment: .leading) {
                                    Text(row.id)
                                    Text(row.detail).font(.caption).foregroundStyle(.secondary)
                                        .monospacedDigit()
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(row.id), \(row.detail)")
                        .accessibilityIdentifier("settings.models.row.\(row.id)")
                        if row.id != model.defaultModelID {
                            Button("Make Default") { Task { await model.setDefaultModel(row.id) } }
                                .accessibilityIdentifier("settings.models.makeDefault.\(row.id)")
                        }
                    }
                }
                Stepper(value: $model.tasksAtOnce, in: 1...16) {
                    LabeledContent("Tasks at once", value: "\(model.tasksAtOnce)")
                }
                .accessibilityIdentifier("settings.models.tasksAtOnce")
                Stepper(value: $model.generationsPerModel, in: 1...16) {
                    LabeledContent("Generations at once per model", value: "\(model.generationsPerModel)")
                }
                .accessibilityIdentifier("settings.models.generationsPerModel")
                Picker("Prompt cache per model", selection: $model.promptCacheGB) {
                    Text("Off").tag(0)
                    ForEach([1, 2, 4, 8], id: \.self) { Text("\($0) GB").tag($0) }
                }
                .help(
                    "Keeps what a model has already read (an agent's instructions and tools, a task's conversation so far) so the next turn starts sooner. At least this much per model; a model with a larger context limit keeps enough for a whole conversation at that limit. Counted when deciding which models fit in memory."
                )
                .accessibilityIdentifier("settings.models.promptCache")
                .tweakTag("settings.models.promptCache")
                Picker("Unload idle models", selection: $model.idleUnload) {
                    ForEach(IdleUnload.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .tweakTag("settings.models.idle")
                if let adding = model.addingModel {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Copying \(adding) into the models folder…").foregroundStyle(.secondary)
                    }
                }
                if let addProblem {
                    Label(addProblem, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                }
            } header: {
                // UI pass 5 Dec: modifiers go on the header (on the Section, its header drew centred).
                Group {
                    Text("Installed models")
                }
                .tweakTag("settings.models.list")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(
                        "Tasks use the default unless their agent names a model (Agents page). A model loads when a task first needs it and stays loaded while memory allows; when a new one doesn't fit, the least recently used idle model unloads first. Generations at once share the GPU: each is slower, the total about the same, so a short task no longer waits behind a long one."
                    )
                    HStack {
                        Text(model.setup.store.root.path).textSelection(.enabled)
                        Spacer()
                        Button("Add Model…", systemImage: "plus") { pickingModel = true }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(model.addingModel != nil)
                            .accessibilityIdentifier("settings.models.add")
                        Button("Add External Engine…", systemImage: "network") { addingEngine = true }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help(
                                "A model another program serves (oMLX, LM Studio…) on this Mac or your network"
                            )
                            .accessibilityIdentifier("settings.models.addEngine")
                            .sheet(isPresented: $addingEngine) { ExternalEngineSheet().environment(model) }
                        Button("Show in Finder", systemImage: "folder") {
                            NSWorkspace.shared.activateFileViewerSelecting([model.setup.store.root])
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            contextSection(rows: model.installedModels)
            depthLoopSection(rows: model.installedModels)

            if let selected {
                profileSection(for: selected)
            }
        }
        .formStyle(.grouped)
        // UAT 2 Dec: the selected model's Save as New Version stays on a 14-inch screen.
        .pinnedActions(shown: selected != nil) {
            if let problem {
                Text(problem).font(.caption).foregroundStyle(.red).lineLimit(2)
                    .accessibilityIdentifier("settings.models.problem")
            } else if let saved {
                Text(saved).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            } else if let selected {
                // Which profile the button saves, since the editor may be scrolled out of view.
                Text("\(selected) · \(taskType.title) profile").font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if let selected {
                Button("Save as New Version") { save(selected) }
                    .keyboardShortcut(.defaultAction)
                    .help("Saves the \(taskType.title) profile shown above as a new version")
                    .accessibilityIdentifier("settings.models.save")
            }
        }
        .fileImporter(isPresented: $pickingModel, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            addProblem = nil
            Task { addProblem = await model.addModel(from: url) }
        }
        .task {
            await model.refreshModels()
            if selected == nil { select(model.defaultModelID ?? model.installedModels.first?.id) }
        }
        .onChange(of: taskType) { load() }
    }

    @ViewBuilder private func profileSection(for id: String) -> some View {
        let history = ProfileDraft.history(of: id, type: taskType, in: model.profiles)
        let inUse = ModelProfile.current(for: id, type: taskType, in: model.profiles)
        Section {
            Picker("Kind of work", selection: $taskType) {
                ForEach(TaskType.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("settings.models.type")
            Text(
                inUse.map {
                    "\(taskType.title) tasks use version \($0.version)\($0.taskType != taskType ? " of the General profile" : ""): \(ProfileDraft.summary($0.settings))."
                } ?? "\(taskType.title) tasks use the app's defaults."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("settings.models.inUse")
            // D-139: a suggested starting point per kind of work; filling the editor saves nothing.
            if let rec = RecommendedProfiles.recommendation(
                for: id,
                type: taskType,
                contextLimit: model.contextLimits[id]
            ) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Suggested for \(rec.family): \(ProfileDraft.summary(rec.settings)). \(rec.source)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Use Suggested") {
                        draft = ProfileDraft(rec.settings)
                        draft.note = "Suggested \(taskType.title) settings for \(rec.family)"
                    }
                    .help("Fills the editor with these settings; Save as New Version keeps them")
                    .accessibilityIdentifier("settings.models.useSuggested")
                }
                .tweakable("settings.models.suggested")
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    field("Temperature", $draft.temperature, "0.6")
                    field("Top-p", $draft.topP, "1")
                    field("Top-k", $draft.topK, "off")
                }
                GridRow {
                    field("Min-p", $draft.minP, "0")
                    field("Repetition penalty", $draft.repetitionPenalty, "off")
                    field("Maximum tokens", $draft.maxTokens, "auto (8192)")
                }
                GridRow {
                    // D-097: whether a thinking model reasons before it answers.
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Thinking").font(.caption).foregroundStyle(.secondary)
                        Picker("Thinking", selection: $draft.thinking) {
                            Text("Model default").tag(Bool?.none)
                            Text("On").tag(Bool?.some(true))
                            Text("Off").tag(Bool?.some(false))
                        }
                        .labelsHidden()
                        .frame(width: 140)
                        .help(
                            "Off answers faster with fewer tokens; On reasons first. Only thinking models are affected."
                        )
                        .accessibilityIdentifier("settings.models.thinking")
                        .tweakTag("settings.models.thinking")
                    }
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Added to the system prompt").font(.caption).foregroundStyle(.secondary)
                ResizableTextEditor(
                    text: $draft.prompt,
                    minHeight: 50,
                    maxHeight: 150,
                    identifier: "settings.models.prompt"
                )
            }
            TextField("Note (why this version)", text: $draft.note)
                .accessibilityIdentifier("settings.models.note")
            if !history.isEmpty {
                DisclosureGroup("History (\(history.count))") {
                    ForEach(history, id: \.version) { version in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading) {
                                Text(
                                    "Version \(version.version) · \(version.createdAt.formatted(date: .abbreviated, time: .shortened))"
                                )
                                Text(ProfileDraft.summary(version.settings)).font(.caption)
                                if !version.note.isEmpty {
                                    Text(version.note).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if version.version != history.first?.version {
                                Button("Restore") { restore(version) }
                                    .accessibilityIdentifier("settings.models.restore.\(version.version)")
                            }
                        }
                    }
                }
            }
        } header: {
            // UI pass 5 Dec: modifiers go on the header (on the Section, its header drew centred).
            Group {
                Text("Profile for \(id)")
            }
            .tweakTag("settings.models.profile")
        } footer: {
            Text(
                "Blank fields keep the app's defaults. Saving adds a version; versions are never changed. A task records the version it starts with. A kind of work without its own profile uses the General one."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func field(_ title: String, _ text: Binding<String>, _ placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextField(title, text: text, prompt: Text(placeholder))
                .labelsHidden()
                .frame(width: 120)
                .accessibilityIdentifier("settings.models.\(title)")
        }
    }

    private func select(_ id: String?) {
        selected = id
        load()
    }

    /// The editor starts from the version in use for this model and kind of work.
    private func load() {
        guard let selected else { return }
        // What this kind of work uses now: its own newest version, else General's, else blank.
        let current = ModelProfile.current(for: selected, type: taskType, in: model.profiles)
        draft = ProfileDraft(current?.settings)
        problem = nil
        saved = nil
    }

    private func save(_ id: String) {
        Task {
            problem = await model.saveProfile(model: id, type: taskType, draft: draft)
            if problem == nil {
                let version =
                    ProfileDraft.history(of: id, type: taskType, in: model.profiles).first?.version ?? 0
                saved = "Saved as version \(version)."
                draft.note = ""
            }
        }
    }

    private func restore(_ version: ModelProfile) {
        draft = ProfileDraft(version.settings)
        draft.note = "Restored version \(version.version)"
        save(version.model)
    }
}

extension ModelsSettingsTab {
    /// D-081: the most context each model's tasks may use. Only lowers the model's own window.
    @ViewBuilder
    func contextSection(rows: [ModelEntry]) -> some View {
        @Bindable var model = model
        if !rows.isEmpty {
            Section {
                ForEach(rows) { entry in
                    Picker(
                        entry.id,
                        selection: Binding(
                            get: { model.contextLimits[entry.id] },
                            set: { model.contextLimits[entry.id] = $0 }
                        )
                    ) {
                        Text(ContextLimitChoices.modelDefaultLabel(native: entry.contextWindow)).tag(
                            Int?.none
                        )
                        let sizes = ContextLimitChoices.modelChoices(
                            native: entry.contextWindow,
                            current: model.contextLimits[entry.id]
                        )
                        ForEach(sizes, id: \.self) { size in
                            Text(
                                size == entry.contextWindow
                                    ? ContextLimitChoices.fullLabel(size)
                                    : "\(ContextLimitChoices.label(size)) tokens"
                            )
                            .tag(Int?.some(size))
                        }
                    }
                    .accessibilityIdentifier("settings.models.context.\(entry.id)")
                }
            } header: {
                // UI pass 5 Dec: modifiers go on the header (on the Section, its header drew centred).
                Group {
                    Text("Context per model")
                }
                .tweakTag("settings.models.context")
            } footer: {
                Text(
                    "The most a model's tasks may read at once: 32K unless you choose more. Long tasks are compacted (older steps summarised) with about 16K tokens left free, so a smaller limit means more compaction but quicker turns and less memory. Larger limits are slow to read: on a 9B model the first read takes about 50 seconds at 40K, 3½ minutes at 128K and 10 minutes at 256K. After that first read each turn starts from the prompt cache, which grows with the limit (about 5 GB at 128K and 10 GB at 256K on the 9B). An agent can use less (Agents page). A GGUF model's server gives each task this much; a change applies the next time the model loads."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }
}

extension ModelsSettingsTab {
    /// D-141 (experimental): run a Qwen4 model's middle layers 2 or 3 times per token. Off by
    /// default; a depth is offered when its sidecar is in the model's `loops` folder.
    @ViewBuilder
    func depthLoopSection(rows: [ModelEntry]) -> some View {
        @Bindable var model = model
        let root = model.mlx.library.root
        let loopable = rows.filter {
            $0.external == nil
                && DepthLoop.supports(model: root.appendingPathComponent($0.id, isDirectory: true))
        }
        if !loopable.isEmpty {
            Section {
                ForEach(loopable) { entry in
                    let available = DepthLoop.availablePasses(
                        in: root.appendingPathComponent(entry.id, isDirectory: true)
                    )
                    Picker(
                        entry.id,
                        selection: Binding(
                            get: { model.depthLoops[entry.id] ?? 1 },
                            set: { model.depthLoops[entry.id] = $0 > 1 ? $0 : nil }
                        )
                    ) {
                        Text("Off").tag(1)
                        ForEach(DepthLoop.depths, id: \.self) { passes in
                            Text(
                                available.contains(passes)
                                    ? "\(passes) passes" : "\(passes) passes (sidecar not installed)"
                            )
                            .tag(passes)
                            .selectionDisabled(!available.contains(passes))
                        }
                    }
                    .accessibilityIdentifier("settings.models.depthLoop.\(entry.id)")
                }
            } header: {
                Group {
                    Text("Depth loop (experimental)")
                }
                .tweakTag("settings.models.depthLoop")
            } footer: {
                Text(
                    "Runs the model's middle layers 2 or 3 times for each token, which may help long coding or reasoning runs. It roughly halves the speed at 3 passes, needs more memory, and turns off the prompt cache between turns, so each turn reads the whole conversation again. In our own coding tests it made no difference. The change applies the next time the model loads. Each depth needs its sidecar in the model's loops folder (loops/default_t2 or loops/default_t3)."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }
}
