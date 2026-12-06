import AppKit
import MinionsCore
import MinionsEngine
import MinionsPresentation
import SwiftUI

/// Tasks (p6-tasks, D-013): the task list with status filters beside the selected task's thread.
struct TasksScreen: View {
    @Environment(AppModel.self) private var model
    @State private var filter: TaskFilter = .all
    /// UAT 26 Nov: which project's tasks are listed.
    @State private var project: ProjectFilter = .any
    /// Tasks waiting on the delete confirmation.
    @State private var deleting: Set<UUID> = []
    /// Tasks being filed under a project (the sheet), or the project being renamed.
    @State private var filing: ProjectSheet.Purpose?
    @State private var managing = false

    private var shown: [TaskRecord] { model.tasks.filtered(filter, project: project) }

    var body: some View {
        @Bindable var model = model
        ResizableSplit(key: "tasks.listWidth", defaultWidth: 340, range: 300...680) {
            VStack(spacing: 0) {
                Picker("Show", selection: $filter) {
                    ForEach(TaskFilter.allCases) { filter in
                        Text("\(filter.title) \(model.tasks.count(filter))").tag(filter)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .padding([.horizontal, .top], 10)
                .tweakTag("tasks.list.filter")
                projectBar
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .tweakTag("tasks.list.project")
                List(shown, selection: $model.selectedTaskID) { task in
                    TaskRow(task: task).tag(task.id)
                }
                .contextMenu(forSelectionType: UUID.self) { ids in
                    rowMenu(ids)
                }
                .onDeleteCommand {
                    if let id = model.selectedTaskID { deleting = [id] }
                }
                .overlay {
                    if shown.isEmpty, project != .any, !model.tasks.filtered(filter).isEmpty {
                        ContentUnavailableView(
                            "No Tasks in This Project",
                            systemImage: "folder",
                            description: Text("Choose All Projects to see every task.")
                        )
                    } else if shown.isEmpty {
                        ContentUnavailableView(
                            filter == .all ? "No Tasks" : "No \(filter.title) Tasks",
                            systemImage: "list.bullet.rectangle",
                            description: Text(filter == .all ? "Start one with New Task (⌘N)." : "")
                        )
                    }
                }
                .accessibilityIdentifier("tasks.list")
                .tweakTag("tasks.list.rows")
                // UAT 24 Nov: the same bottom bar as Agents, Schedules and Skills.
                ActionBar {
                    Button {
                        model.composing = true
                    } label: {
                        Label("New Task", systemImage: "plus")
                    }
                    .help("Start a new task (⌘N)")
                    .accessibilityIdentifier("tasks.new")
                    Spacer()
                    if let id = model.selectedTaskID, let task = model.tasks.task(id) {
                        Button("Delete Task", systemImage: "trash") { deleting = [id] }
                            .labelStyle(.iconOnly)
                            .disabled(!task.state.isTerminal)
                            .help(
                                task.state.isTerminal
                                    ? "Delete this task (⌫)" : "Cancel the task before deleting it"
                            )
                            .accessibilityIdentifier("tasks.delete")
                    }
                }
                .tweakTag("tasks.list.bar")
            }
        } trailing: {
            Group {
                if let id = model.selectedTaskID {
                    TaskThreadView(taskID: id)
                        .id(id)
                } else {
                    ContentUnavailableView("Select a Task", systemImage: "text.bubble")
                }
            }
            .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(isPresented: $model.composing) {
            TaskComposer()
                .environment(model)
        }
        .sheet(isPresented: $managing) {
            ManageProjectsSheet().environment(model)
        }
        .sheet(item: $filing) { purpose in
            ProjectSheet(purpose: purpose) { renamedTo in
                if case .rename(let old) = purpose, project == .named(old) {
                    project = renamedTo.map(ProjectFilter.named) ?? .none
                }
            }
            .environment(model)
        }
        .confirmationDialog(
            deleting.count == 1 ? "Delete this task?" : "Delete \(deleting.count) tasks?",
            isPresented: Binding(get: { !deleting.isEmpty }, set: { if !$0 { deleting = [] } })
        ) {
            Button("Delete", role: .destructive) {
                let ids = deleting
                deleting = []
                Task { await model.deleteTasks(ids) }
            }
            .accessibilityIdentifier("tasks.delete.confirm")
        } message: {
            Text(
                "Its steps, messages and workspace copy are deleted. Subtasks are kept. Changes already applied to your files stay, and the audit log keeps its entries. This can't be undone."
            )
        }
        .alert(
            "MLX-Minions",
            isPresented: Binding(
                get: { model.actionProblem != nil },
                set: { if !$0 { model.actionProblem = nil } }
            )
        ) {
            Button("OK") { model.actionProblem = nil }
        } message: {
            Text(model.actionProblem ?? "")
        }
        .tweakTag("tasks.page")
    }

    // MARK: Projects (UAT 26 Nov)

    private var projectBar: some View {
        HStack(spacing: 6) {
            Menu {
                Picker("Project", selection: $project) {
                    Text("All Projects").tag(ProjectFilter.any)
                    Text("No Project").tag(ProjectFilter.none)
                    if !model.tasks.projects.isEmpty { Divider() }
                    ForEach(model.tasks.projects, id: \.self) { name in
                        Text(name).tag(ProjectFilter.named(name))
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Label(projectTitle, systemImage: "folder")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityIdentifier("tasks.project.filter")
            Spacer(minLength: 0)
            if case .named(let name) = project {
                Button("Rename…") { filing = .rename(name) }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .accessibilityIdentifier("tasks.project.rename")
            }
            // D-125: rename, merge and remove projects in one place.
            Button("Manage Projects…", systemImage: "folder.badge.gearshape") { managing = true }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Rename, merge or remove projects")
                .accessibilityIdentifier("tasks.project.manage")
        }
        .font(.callout)
        .onChange(of: model.tasks.projects) { _, names in
            if case .named(let name) = project, !names.contains(name) { project = .any }
        }
    }

    private var projectTitle: String {
        switch project {
        case .any: "All Projects"
        case .none: "No Project"
        case .named(let name): name
        }
    }

    @ViewBuilder
    private func rowMenu(_ ids: Set<UUID>) -> some View {
        if !ids.isEmpty {
            Button("Move to Project…", systemImage: "folder") { filing = .file(ids) }
            let filed = ids.compactMap { model.tasks.task($0)?.project }
            if !model.tasks.projects.isEmpty {
                Menu("Move to") {
                    ForEach(model.tasks.projects, id: \.self) { name in
                        Button(name) { Task { for id in ids { await file(id, name) } } }
                    }
                }
            }
            if !filed.isEmpty {
                Button("Remove from Project", systemImage: "folder.badge.minus") {
                    Task { for id in ids { await file(id, nil) } }
                }
            }
            Divider()
            let finished = ids.allSatisfy { model.tasks.task($0)?.state.isTerminal == true }
            Button(
                ids.count == 1 ? "Delete Task…" : "Delete \(ids.count) Tasks…",
                systemImage: "trash",
                role: .destructive
            ) {
                deleting = ids
            }
            .disabled(!finished)
        }
    }

    private func file(_ id: UUID, _ name: String?) async {
        if let problem = await model.setProject(id, name) { model.actionProblem = problem }
    }
}

/// UAT 26 Nov: file tasks under a project (new or existing), or rename a project.
struct ProjectSheet: View {
    enum Purpose: Identifiable, Hashable {
        case file(Set<UUID>)
        case rename(String)

        var id: Self { self }
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let purpose: Purpose
    /// Called after a rename with the new name (nil: the tasks were unfiled).
    var renamed: (String?) -> Void = { _ in }
    @State private var name = ""
    @State private var problem: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title3.weight(.semibold))
            ProjectNameField(name: $name, prompt: "Project name", excluding: renamedProject, onSubmit: save)
            Text(hint).font(.caption).foregroundStyle(.secondary)
            if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(actionTitle, action: save)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(busy)
                    .accessibilityIdentifier("project.save")
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear {
            switch purpose {
            case .rename(let old): name = old
            case .file(let ids):
                let current = Set(ids.map { model.tasks.task($0)?.project })
                if current.count == 1, let only = current.first, let only { name = only }
            }
        }
        .tweakTag("tasks.projectSheet")
    }

    private var title: String {
        switch purpose {
        case .file(let ids): ids.count == 1 ? "Move Task to Project" : "Move \(ids.count) Tasks to Project"
        case .rename(let old): "Rename “\(old)”"
        }
    }

    private var hint: String {
        switch purpose {
        case .file: "Type a new project or pick one. Leave it empty to file the task under no project."
        case .rename:
            "Every task in the project moves to the new name; an existing project's name merges the two. Leave it empty to remove the project from its tasks."
        }
    }

    private var renamedProject: String? {
        if case .rename(let old) = purpose { return old }
        return nil
    }

    private var actionTitle: String {
        if case .rename = purpose { return "Rename" }
        return "Move"
    }

    private func save() {
        busy = true
        Task {
            switch purpose {
            case .file(let ids):
                for id in ids {
                    problem = await model.setProject(id, name)
                    if problem != nil { break }
                }
            case .rename(let old):
                problem = await model.renameProject(old, to: name)
                if problem == nil { renamed(try? TaskProject.normalize(name)) }
            }
            busy = false
            if problem == nil { dismiss() }
        }
    }
}

/// One row of the task list: the request, its state, agent and when.
struct TaskRow: View {
    static let height: CGFloat = 54
    @Environment(AppModel.self) private var model
    let task: TaskRecord

    var body: some View {
        // A fixed height: the list caches the height it measured when a row was inserted, so a
        // new task's row kept one line and lost its second (seen 20 Nov).
        VStack(alignment: .leading, spacing: 3) {
            Text(task.request)
                .lineLimit(2)
                .font(.body)
                .frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                // UI pass 5 Dec: one line whatever the lengths; the state and age never truncate,
                // the agent name gives way before them and the project before the agent.
                StateBadge(state: task.state)
                    .fixedSize()
                Text(task.agentSnapshot?.name ?? "")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                    .layoutPriority(1)
                let subtasks = model.tasks.subtasks(of: task.id).count
                if subtasks > 0 {
                    Label("\(subtasks)", systemImage: "arrow.turn.down.right")
                        .foregroundStyle(.secondary)
                        .help("\(subtasks) subtask\(subtasks == 1 ? "" : "s")")
                }
                Spacer(minLength: 0)
                if let project = task.project {
                    Label(project, systemImage: "folder")
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                        .help("Project: \(project)")
                }
                Text(task.createdAt, style: .relative)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
            }
            .font(.caption)
        }
        .frame(height: TaskRow.height, alignment: .topLeading)
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .tweakTag("tasks.list.row")
    }
}

/// A task's state as a small labelled symbol. Semantic colours only.
struct StateBadge: View {
    let state: TaskState

    var body: some View {
        Label(title, systemImage: symbol)
            .labelStyle(.titleAndIcon)
            .foregroundStyle(style)
    }

    private var title: String {
        switch state {
        case .queued: "Queued"
        case .running: "Running"
        case .waiting: "Waiting"
        case .completed: "Done"
        case .failed: "Failed"
        case .cancelled: "Cancelled"
        }
    }

    private var symbol: String {
        switch state {
        case .queued: "clock"
        case .running: "play.circle.fill"
        case .waiting: "questionmark.bubble.fill"
        case .completed: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .cancelled: "xmark.circle"
        }
    }

    private var style: AnyShapeStyle {
        switch state {
        case .running, .waiting: AnyShapeStyle(.tint)
        case .failed: AnyShapeStyle(.red)
        default: AnyShapeStyle(.secondary)
        }
    }
}

/// The selected task as a thread (D-013 C), re-read whenever its status event arrives.
struct TaskThreadView: View {
    @Environment(AppModel.self) private var model
    let taskID: UUID
    @State private var thread: TaskThread?
    @State private var answer = AnswerDraft()
    @State private var followUp = FollowUpDraft()
    @State private var busy = false
    @AppStorage("tasks.thread.plain") private var plain = false
    @State private var savingTemplate = false
    /// UAT 30 Nov: the running turn as it streams (memory only; the stored step replaces it).
    @State private var liveTurn: LiveTurn?

    var body: some View {
        VStack(spacing: 0) {
            if let thread {
                header(thread.task)
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(thread.items) { item in
                                ThreadItemView(
                                    item: item,
                                    running: thread.task.state == .running,
                                    plain: plain,
                                    requestImages: thread.requestImages
                                )
                                .id(item.id)
                            }
                            if let liveTurn, thread.task.state == .running {
                                LiveTurnView(turn: liveTurn).id("live")
                            }
                            if let outcome = thread.outcome {
                                OutcomeBanner(outcome: outcome)
                            }
                            ChangesCard(task: thread.task)
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .onChange(of: thread.items.count) {
                        if let last = thread.items.last {
                            withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                    }
                    .onChange(of: liveTurn) {
                        if liveTurn != nil { proxy.scrollTo("live", anchor: .bottom) }
                    }
                    .tweakTag("tasks.thread.items")
                }
                Divider()
                footer(thread)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: model.revisions[taskID, default: 0]) {
            if let detail = await model.detail(of: taskID) { thread = TaskThread(detail) }
        }
        .task(id: taskID) {
            liveTurn = nil
            for await update in await model.live.updates(for: taskID) { liveTurn = update }
        }
        .accessibilityIdentifier("tasks.thread")
        .tweakTag("tasks.thread")
    }

    private func header(_ task: TaskRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                StateBadge(state: task.state).font(.callout)
                Text(task.agentSnapshot?.name ?? "Agent").font(.callout.weight(.medium))
                Spacer()
                Text(
                    "\(task.usage.steps) steps · \(task.usage.toolCalls) tool calls · \(task.usage.tokens) tokens · \(Int(task.usage.wallClockSeconds)) s"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                Button("Save as Template…", systemImage: "square.on.square") { savingTemplate = true }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Save this task's request, agent and grants as a template")
                    .accessibilityIdentifier("tasks.thread.saveTemplate")
                    .sheet(isPresented: $savingTemplate) { SaveTemplateSheet(task: task) }
                Button("Audit", systemImage: "checkmark.shield") { model.openAudit(task: task.id) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Show this task's entries in the audit log")
                    .accessibilityIdentifier("tasks.thread.audit")
                    .monospacedDigit()
            }
            // BUG-05: chips and labels wrap as whole items (a squeezed HStack broke them into
            // one to three letters a line); the format toggle keeps its own place on the right.
            HStack(alignment: .top, spacing: 6) {
                FlowLayout(spacing: 6) {
                    ForEach(GrantChip.allCases.filter { $0.capabilities.isSubset(of: task.grants) }) { chip in
                        Label(chip.title, systemImage: chip.symbol)
                            .font(.caption)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                    }
                    ProjectMenu(task: task).fixedSize()
                    if task.state.isTerminal { TrainingExampleMenu(task: task).fixedSize() }
                    if let folder = task.workspace {
                        Label(folder.lastPathComponent, systemImage: "externaldrive")
                            .font(.caption)
                            .lineLimit(1)
                            .fixedSize()
                            .foregroundStyle(.secondary)
                            .help(folder.path)
                    }
                    // RT-007: which model ran the task, the kind of work and the profile version.
                    // BUG-04: a queued task names the model it will start on.
                    Label(
                        "\(TaskStatusText.model(recorded: task.modelID, state: task.state, agentModel: task.agentSnapshot?.model, defaultModel: model.defaultModelID)) · \(task.taskType.title)\(task.modelProfile.map { " · profile v\($0.version)" } ?? "")",
                        systemImage: "cpu"
                    )
                    .font(.caption)
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundStyle(.secondary)
                    .help(
                        task.modelProfile.map { ProfileDraft.summary($0.settings) }
                            ?? "The app's default settings"
                    )
                    .accessibilityIdentifier("thread.model")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                FormatToggle(plain: $plain).fixedSize()
            }
            // Track A: why a failed task stopped, in one fixed line (the thread has the detail).
            if let cause = TaskStatusText.failure(state: task.state, reason: task.failureReason) {
                Label(cause, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
                    .help(task.failureReason ?? cause)
                    .accessibilityIdentifier("thread.failureCause")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .tweakTag("tasks.thread.header")
    }

    private func continueTask(_ id: UUID) {
        guard followUp.problems.isEmpty, !busy else { return }
        busy = true
        Task {
            if await model.continueTask(id, followUp) { followUp = FollowUpDraft() }
            busy = false
        }
    }

    @ViewBuilder
    private func footer(_ thread: TaskThread) -> some View {
        let task = thread.task
        HStack(alignment: .bottom, spacing: 8) {
            if let question = thread.pendingQuestion {
                TextField("Answer: \(question.text)", text: $answer.text, axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { send() }
                    .accessibilityIdentifier("tasks.thread.answerField")
                Button("Answer") { send() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!answer.problems.isEmpty || busy)
            } else if FollowUpDraft.canContinue(task) {
                ImageAttachments(images: $followUp.images, compact: true)
                    .accessibilityIdentifier("tasks.thread.followUpImages")
                    .tweakTag("tasks.thread.followUpImages")
                TextField("Follow up on this task…", text: $followUp.text, axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.roundedBorder)
                    // UAT 30 Nov: Return sends (Option-Return adds a line).
                    .onSubmit { continueTask(task.id) }
                    .accessibilityIdentifier("tasks.thread.followUpField")
                Button("Continue") { continueTask(task.id) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!followUp.problems.isEmpty || busy)
            } else {
                Text(TaskStatusText.footer(state: task.state, paused: model.agentsPaused))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("tasks.thread.status")
                Spacer()
            }
            if !task.state.isTerminal {
                Button("Cancel", role: .destructive) {
                    Task { await model.cancel(task.id) }
                }
                .accessibilityIdentifier("tasks.thread.cancel")
            }
        }
        .padding(12)
        .tweakTag("tasks.thread.footer")
    }

    private func send() {
        guard answer.problems.isEmpty, !busy else { return }
        busy = true
        Task {
            if await model.answer(taskID, answer) { answer = AnswerDraft() }
            busy = false
        }
    }
}

/// One item of a thread.
struct ThreadItemView: View {
    let item: TaskThread.Item
    let running: Bool
    var plain = false
    /// rt-006: shown in the request's bubble.
    var requestImages: [ChatImage] = []

    var body: some View {
        switch item {
        case .request(_, let text, let continues):
            VStack(alignment: .trailing, spacing: 4) {
                if continues != nil {
                    Label("Follow-up", systemImage: "arrow.uturn.forward").font(.caption).foregroundStyle(
                        .secondary
                    )
                }
                VStack(alignment: .trailing, spacing: 8) {
                    if !requestImages.isEmpty {
                        ThreadImages(images: requestImages)
                    }
                    Text(text)
                        .textSelection(.enabled)
                }
                .padding(10)
                .background(.tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 10))
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .tweakTag("tasks.thread.request")
        case .images(_, let images):
            VStack(alignment: .leading, spacing: 4) {
                Label(
                    images.count == 1 ? "Image shown to the agent" : "Images shown to the agent",
                    systemImage: "photo"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                ThreadImages(images: images)
            }
            .tweakTag("tasks.thread.images")
        case .reasoning(_, let text):
            Expander {
                Label("Reasoning", systemImage: "brain").font(.callout).foregroundStyle(.secondary)
            } content: {
                Text(text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .tweakTag("tasks.thread.reasoning")
        case .notice(_, let text):
            Label(text, systemImage: "info.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .tweakTag("tasks.thread.notice")
        case .tool(_, let name, let arguments, let result):
            // UAT 1 Dec: a DisclosureGroup holding a ScrollView didn't collapse again in the lazy
            // thread; the Expander shows its content only while open.
            Expander {
                HStack(spacing: 6) {
                    if result == nil && running {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "wrench.and.screwdriver").foregroundStyle(.secondary)
                    }
                    Text(name).font(.callout.monospaced())
                    Text(arguments).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            } content: {
                if let result {
                    let shown = String(result.prefix(8_000)) + (result.count > 8_000 ? "\n…" : "")
                    let body = Text(shown)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    // Short results as they are; long ones scroll in a fixed-height box.
                    if shown.count <= 1_200, shown.split(separator: "\n").count <= 12 {
                        body
                    } else {
                        ScrollView(.vertical) { body }.frame(height: 240)
                    }
                }
            }
            .tweakTag("tasks.thread.tool")
        case .message(_, let text, let isFinal):
            VStack(alignment: .leading, spacing: 4) {
                if isFinal {
                    Label("Answer", systemImage: "checkmark.seal").font(.caption.weight(.semibold))
                        .foregroundStyle(
                            .tint
                        )
                }
                SafeMarkdownView(text: text, plain: plain)
            }
            .tweakTag("tasks.thread.message")
        case .question(_, let text, let answer):
            VStack(alignment: .leading, spacing: 6) {
                Label(text, systemImage: "questionmark.bubble").font(.body.weight(.medium))
                if let answer {
                    Text(answer).foregroundStyle(.secondary).padding(.leading, 26)
                } else {
                    Text("Waiting for your answer below.").font(.caption).foregroundStyle(.secondary).padding(
                        .leading,
                        26
                    )
                }
            }
            .padding(10)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
            .tweakTag("tasks.thread.question")
        }
    }
}

/// UAT 30 Nov: the turn the model is writing now: its reasoning (last lines, growing) and its
/// text so far. Replaced by the stored steps when the turn ends.
struct LiveTurnView: View {
    let turn: LiveTurn

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !turn.reasoning.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Label("Thinking…", systemImage: "brain").font(.callout).foregroundStyle(.secondary)
                }
                Text(Self.tail(turn.reasoning))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .tweakTag("tasks.thread.live.reasoning")
            }
            if !turn.text.isEmpty {
                Text(turn.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .tweakTag("tasks.thread.live.text")
            } else if turn.reasoning.isEmpty {
                ProgressView().controlSize(.small)
            }
        }
        .accessibilityIdentifier("tasks.thread.live")
        .tweakTag("tasks.thread.live")
    }

    /// The last ~1,500 characters, so a long chain of thought stays readable while it grows.
    static func tail(_ text: String) -> String {
        text.count > 1500 ? "…" + text.suffix(1500) : text
    }
}

struct OutcomeBanner: View {
    let outcome: TaskThread.Outcome

    var body: some View {
        switch outcome {
        case .failed(let reason):
            Label(reason, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .tweakTag("tasks.thread.outcome")
        case .cancelled:
            Label("Cancelled", systemImage: "xmark.circle").foregroundStyle(.secondary)
                .tweakTag("tasks.thread.outcome")
        }
    }
}

/// New task (D-013 C): agent, request, grant chips, workspace folder.
struct TaskComposer: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var draft = TaskDraft(agent: nil, webEnabled: false)
    @State private var choosingFolder = false
    @State private var busy = false

    private func start() {
        guard draft.problems.isEmpty, !busy else { return }
        busy = true
        Task {
            if await model.submit(draft) { dismiss() }
            busy = false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Task").font(.title2.weight(.semibold))
            if model.agents.isEmpty {
                HStack {
                    Text("There are no agents yet.").foregroundStyle(.secondary)
                    Button("Create Scout") {
                        Task { draft.agent = await model.createDefaultAgent() }
                    }
                    .accessibilityIdentifier("composer.createScout")
                }
            } else {
                Picker(
                    "Agent",
                    selection: Binding(
                        get: { draft.agent?.id },
                        set: { id in draft.agent = model.agents.first { $0.id == id } }
                    )
                ) {
                    ForEach(model.agents) { agent in Text(agent.name).tag(Optional(agent.id)) }
                }
                .accessibilityIdentifier("composer.agent")
                .tweakTag("composer.agent")
            }
            VStack(alignment: .leading, spacing: 4) {
                Picker("Kind of work", selection: $draft.taskType) {
                    ForEach(TaskType.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .help("Picks the model profile (Settings ▸ Models)")
                .accessibilityIdentifier("composer.taskType")
                Text(
                    "Model: \(draft.agent?.model ?? model.defaultModelID.map { "\($0) (default)" } ?? "none installed")"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("composer.model")
            }
            .tweakTag("composer.taskType")
            // UAT 30 Nov: Return starts the task when it is ready; Shift-Return adds a line.
            ResizableTextEditor(text: $draft.request, minHeight: 110) {
                guard draft.problems.isEmpty, !busy else { return false }
                start()
                return true
            }
            .overlay(alignment: .topLeading) {
                if draft.request.isEmpty {
                    Text("What should the agent do?").foregroundStyle(.tertiary).padding(6)
                        .allowsHitTesting(false)
                }
            }
            .padding(4)
            .background(.background, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
            .accessibilityIdentifier("composer.request")
            .tweakTag("composer.request")
            HStack(spacing: 6) {
                ForEach(GrantChip.allCases) { chip in
                    let availability = draft.availability(chip)
                    Toggle(isOn: Binding(get: { draft.isOn(chip) }, set: { _ in draft.toggle(chip) })) {
                        Label(chip.title, systemImage: chip.symbol)
                    }
                    .toggleStyle(.button)
                    .disabled(availability != .available)
                    .help(help(chip, availability))
                    .accessibilityIdentifier("composer.grant.\(chip.rawValue)")
                }
            }
            .tweakTag("composer.grants")
            HStack {
                Button(draft.workspace == nil ? "Choose Folder…" : "Change Folder…") { choosingFolder = true }
                if let folder = draft.workspace {
                    Label(folder.path, systemImage: "folder").lineLimit(1).truncationMode(.middle)
                    Button("Remove", systemImage: "xmark.circle.fill") { draft.workspace = nil }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                } else {
                    Text("No workspace folder").foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            .tweakTag("composer.workspace")
            // rt-006 (D-076): images the agent sees with the request (cleaned on the way in).
            ImageAttachments(images: $draft.images)
                .accessibilityIdentifier("composer.addImages")
                .font(.callout)
                .tweakTag("composer.images")
            ProjectNameField(name: $draft.project)
                .accessibilityIdentifier("composer.project")
                .font(.callout)
                .tweakTag("composer.project")
            if let problem = draft.problems.first, !draft.request.isEmpty {
                Text(problem).font(.caption).foregroundStyle(.secondary)
            }
            if let warning = draft.webWarning {
                Label(warning, systemImage: "globe.badge.chevron.backward")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .tweakTag("composer.webWarning")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Start") { start() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(!draft.problems.isEmpty || busy)
                    .accessibilityIdentifier("composer.start")
            }
        }
        .padding(20)
        .frame(width: 560)
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { draft.workspace = url }
        }
        .task {
            await model.loadAgents()
            draft.webEnabled = model.webEnabled
            // D-056: Onion is offered while the MLX-Minions exit runs Tor and carries traffic.
            if case .ready(let mode, _) = model.exitState { draft.onionEnabled = mode.usesTor }
            if let template = model.templateToStart {
                draft.apply(template, agents: model.agents)
                model.templateToStart = nil
            } else if let id = model.agentToStart, let agent = model.agents.first(where: { $0.id == id }) {
                draft.agent = agent
                model.agentToStart = nil
            } else if draft.agent == nil {
                draft.agent = model.agents.first
            }
        }
        .tweakTag("composer.page")
    }

    private func help(_ chip: GrantChip, _ availability: ChipAvailability) -> String {
        if case .unavailable(let why) = availability { return why }
        return "Let the agent \(chip.title.lowercased()) for this task only"
    }
}

/// The thread header's project: shows it and moves the task (UAT 26 Nov).
private struct ProjectMenu: View {
    @Environment(AppModel.self) private var model
    let task: TaskRecord
    @State private var filing = false

    var body: some View {
        Menu {
            ForEach(model.tasks.projects, id: \.self) { name in
                Button(name) { move(name) }.disabled(name == task.project)
            }
            if !model.tasks.projects.isEmpty { Divider() }
            Button("New Project…") { filing = true }
            if task.project != nil { Button("Remove from Project") { move(nil) } }
        } label: {
            Label(task.project ?? "No Project", systemImage: "folder")
                .font(.caption)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .foregroundStyle(.secondary)
        .help("The project this task is filed under")
        .accessibilityIdentifier("thread.project")
        .sheet(isPresented: $filing) {
            ProjectSheet(purpose: .file([task.id])).environment(model)
        }
    }

    private func move(_ name: String?) {
        Task { if let problem = await model.setProject(task.id, name) { model.actionProblem = problem } }
    }
}

/// SE-004 (D-103): whether a finished task is in the training data, and the user's choice.
/// Keep needs a completed task; the reason it is in or out is the menu's first line.
private struct TrainingExampleMenu: View {
    @Environment(AppModel.self) private var model
    let task: TaskRecord
    @State private var status: TraceDataset.Status?

    var body: some View {
        Group {
            if let status {
                Menu {
                    Text(TrainingExampleText.reason(status))
                    Divider()
                    Button("Keep as Training Example", systemImage: "checkmark.seal") { set(.kept) }
                        .disabled(!TrainingExampleText.canKeep(status, state: task.state))
                    Button("Don't Use for Training", systemImage: "xmark.seal") { set(.rejected) }
                        .disabled(status.verdict == .rejected)
                    if status.verdict != nil {
                        Button("Clear My Choice", systemImage: "arrow.uturn.backward") { set(nil) }
                    }
                } label: {
                    Label(TrainingExampleText.title(status), systemImage: TrainingExampleText.symbol(status))
                        .font(.caption)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .foregroundStyle(status.exclusion == nil ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .help(TrainingExampleText.reason(status))
                .accessibilityIdentifier("thread.trainingExample")
                .tweakTag("tasks.thread.header.training")
            } else {
                // An empty Group never appears, so its .task would never load the status.
                Color.clear.frame(width: 0, height: 0)
            }
        }
        .task(id: model.revisions[task.id, default: 0]) { status = await model.trainingStatus(task.id) }
    }

    private func set(_ verdict: TraceVerdict?) {
        Task {
            if let problem = await model.setTrainingVerdict(task.id, verdict) {
                model.actionProblem = problem
            }
        }
    }
}

/// rt-006: Add Images… with thumbnails of what is attached; each picture is cleaned by
/// `ImageIntake` (re-encoded, metadata removed, size capped) before anything keeps it.
struct ImageAttachments: View {
    @Binding var images: [ChatImage]
    /// The follow-up bar: an icon button and small thumbnails.
    var compact = false
    @State private var choosing = false
    @State private var problem: String?

    var body: some View {
        HStack(spacing: 8) {
            Button("Add Images…", systemImage: "photo.on.rectangle") { choosing = true }
                .labelStyle(compact ? AnyLabelStyle(.iconOnly) : AnyLabelStyle(.titleAndIcon))
                .buttonStyle(.borderless)
                .disabled(images.count >= TaskLimits.maxImagesPerMessage)
                .help(
                    "Add images for the agent to look at (its model must be able to see images; the Qwen3.5 MLX models can)"
                )
            ForEach(Array(images.enumerated()), id: \.offset) { index, image in
                HStack(spacing: 4) {
                    if let picture = NSImage(contentsOf: image.file) {
                        Image(nsImage: picture).resizable().scaledToFill().frame(width: 28, height: 28)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    Button("Remove", systemImage: "xmark.circle.fill") { images.remove(at: index) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
                .help(image.source)
            }
            if let problem {
                Text(problem).font(.caption).foregroundStyle(.red).lineLimit(2)
                    .frame(maxWidth: compact ? 220 : .infinity, alignment: .leading)
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.image], allowsMultipleSelection: true) {
            result in
            guard case .success(let urls) = result else { return }
            problem = nil
            for url in urls.prefix(TaskLimits.maxImagesPerMessage - images.count) {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    let data = try Data(contentsOf: url)
                    images.append(
                        try ImageIntake.intake(
                            data,
                            source: "attached: \(url.lastPathComponent)",
                            into: ImageIntake.defaultFolder
                        )
                    )
                } catch {
                    problem =
                        "\(url.lastPathComponent): \((error as? LocalizedError)?.errorDescription ?? "couldn't be read")"
                }
            }
        }
    }
}

/// A type-erased label style, so one button can switch between icon-only and title-and-icon.
struct AnyLabelStyle: LabelStyle {
    private let make: (Configuration) -> AnyView
    init<S: LabelStyle>(_ style: S) { make = { AnyView(style.makeBody(configuration: $0)) } }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}

/// rt-006: images in the thread as thumbnails; click one to open it in Preview (the cleaned copy
/// the model saw, never the original file).
struct ThreadImages: View {
    let images: [ChatImage]

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Array(images.enumerated()), id: \.offset) { _, image in
                Group {
                    if let picture = NSImage(contentsOf: image.file) {
                        Image(nsImage: picture).resizable().scaledToFit()
                    } else {
                        Label("Image missing", systemImage: "photo.badge.exclamationmark")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: 160, maxHeight: 120)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
                .onTapGesture { NSWorkspace.shared.open(image.file) }
                .help("\(image.source) · \(image.width)×\(image.height) · click to open")
                .accessibilityLabel(image.source)
                .accessibilityAddTraits(.isButton)
            }
        }
    }
}

/// UAT 1 Dec: an expandable thread row. Its own open state and a chevron button; the content is
/// built only while open (a DisclosureGroup around a ScrollView wouldn't collapse in the lazy
/// thread list).
struct Expander<Label: View, Content: View>: View {
    @ViewBuilder let label: () -> Label
    @ViewBuilder let content: () -> Content
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                open.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .frame(width: 12)
                    label()
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(open ? "expanded" : "collapsed")
            .accessibilityAddTraits(.isButton)
            if open {
                content().padding(.leading, 18)
            }
        }
    }
}
