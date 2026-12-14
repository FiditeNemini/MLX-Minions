import MinionsCore
import MinionsEngine
import MinionsPresentation
import SwiftUI
import UniformTypeIdentifiers

/// Agents (p6-agents, RT-010): the profiles tasks run as. A task runs from a copy of its agent
/// taken when it was submitted (D-018), so editing an agent changes only tasks started later.
struct AgentsScreen: View {
    @Environment(AppModel.self) private var model
    @State private var selection: UUID?
    @State private var draft: AgentDraft?
    /// The team being renamed, and the name typed for it.
    @State private var renaming: String?
    @State private var renameText = ""
    /// D-094: Add Team ▸ More Teams… (the starter-teams picker, with the Teams folder).
    @State private var pickingTeams = false
    /// D-080: collapsed team headings on this Mac (lower-cased names, one per line).
    @AppStorage("agents.collapsedTeams") private var collapsedTeams = ""

    var body: some View {
        ResizableSplit(key: "agents.listWidth", defaultWidth: 300, range: 280...560) {
            VStack(spacing: 0) {
                List(selection: $selection) {
                    let groups = AgentGroup.grouped(model.agents, styles: model.teamStyles)
                    ForEach(groups) { group in
                        Section {
                            if !isCollapsed(group) {
                                ForEach(group.agents) { agent in
                                    AgentRow(agent: agent, colour: group.colour)
                                        .tag(agent.id)
                                        .contextMenu {
                                            // User 5 Dec: start a task for this agent from its row.
                                            Button(
                                                "New Task for \u{201C}\(agent.name)\u{201D}…",
                                                systemImage: "square.and.pencil"
                                            ) {
                                                model.startTask(for: agent.id)
                                            }
                                            .accessibilityIdentifier("agents.row.newTask")
                                            Divider()
                                            moveMenu(for: agent)
                                        }
                                }
                            }
                        } header: {
                            TeamHeader(group: group, collapsed: isCollapsed(group)) { toggle(group) }
                                .contextMenu { teamMenu(for: group, order: groups.compactMap(\.team)) }
                                .draggable(TeamDrag(name: group.team ?? ""))
                                .dropDestination(for: TeamDrag.self) { items, _ in
                                    guard let moved = items.first?.name, !moved.isEmpty else { return false }
                                    let order = groups.compactMap(\.team)
                                    let new = AgentGroup.moving(moved, before: group.team, in: order)
                                    guard new != order else { return false }
                                    Task { await model.setTeamOrder(new) }
                                    return true
                                }
                                .accessibilityIdentifier("agents.team.\(group.title)")
                                .tweakTag("agents.list.teamHeader")
                        }
                    }
                }
                // Sectioned rows otherwise get one line's height and clip the grants caption.
                .environment(\.defaultMinListRowHeight, 38)
                .overlay {
                    if model.agents.isEmpty {
                        ContentUnavailableView(
                            "No Agents",
                            systemImage: "person.2",
                            description: Text(
                                "Add one with New Agent, or add a ready-made team with Add Team."
                            )
                        )
                    }
                }
                .accessibilityIdentifier("agents.list")
                .tweakTag("agents.list")
                ActionBar {
                    Button {
                        selection = nil
                        draft = .new()
                    } label: {
                        Label("New Agent", systemImage: "plus")
                    }
                    .fixedSize()
                    .accessibilityIdentifier("agents.new")
                    Spacer()
                    Menu {
                        ForEach(TeamTemplate.all) { template in
                            let missing = template.missing(from: model.agents)
                            Button {
                                Task { await model.addTeam(template) }
                            } label: {
                                Text(template.name)
                                Text(template.summary)
                            }
                            .disabled(missing.isEmpty)
                            .help("Adds " + missing.map(\.name).joined(separator: ", "))
                        }
                        Divider()
                        Button("More Teams…") { pickingTeams = true }
                            .help("Choose several teams, including team files in your Teams folder")
                    } label: {
                        Label("Add Team", systemImage: "person.3")
                    }
                    .menuStyle(.button)
                    .fixedSize()
                    .help("Adds a ready-made team of agents; names you already use are skipped")
                    .accessibilityIdentifier("agents.addTeam")
                    .tweakTag("agents.list.addTeam")
                }
            }
        } trailing: {

            Group {
                if draft != nil {
                    AgentEditor(draft: Binding(get: { draft ?? .new() }, set: { draft = $0 })) { saved in
                        selection = saved
                        if saved == nil { draft = nil }
                    }
                    .id(draft?.id)
                } else {
                    ContentUnavailableView("Select an Agent", systemImage: "person.crop.circle")
                }
            }
            .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
        }
        .task { await model.loadAgents() }
        .onChange(of: selection) {
            if let id = selection, let agent = model.agents.first(where: { $0.id == id }) {
                draft = AgentDraft(agent)
            }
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
        .alert(
            "Rename Team",
            isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })
        ) {
            TextField("Team", text: $renameText)
            Button("Rename") {
                if let team = renaming { Task { await model.renameTeam(team, to: renameText) } }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        } message: {
            Text("Every agent in the team moves to the new name. Leave it blank to ungroup them.")
        }
        .sheet(isPresented: $pickingTeams) { StarterTeamsSheet { pickingTeams = false } }
        .tweakTag("agents.page")
    }

    // MARK: Team headers (D-080)

    private func key(_ group: AgentGroup) -> String { group.team?.lowercased() ?? "\u{1}none" }

    private var collapsed: Set<String> {
        Set(collapsedTeams.split(separator: "\n").map(String.init))
    }

    private func isCollapsed(_ group: AgentGroup) -> Bool { collapsed.contains(key(group)) }

    private func toggle(_ group: AgentGroup) {
        var set = collapsed
        if set.remove(key(group)) == nil { set.insert(key(group)) }
        collapsedTeams = set.sorted().joined(separator: "\n")
    }

    private func setAll(collapsed: Bool) {
        let groups = AgentGroup.grouped(model.agents, styles: model.teamStyles)
        collapsedTeams = collapsed ? groups.map(key).sorted().joined(separator: "\n") : ""
    }

    /// A heading's menu: colour, place, collapse, rename.
    @ViewBuilder private func teamMenu(for group: AgentGroup, order: [String]) -> some View {
        if let team = group.team {
            Menu("Colour") {
                Button("None") { Task { await model.setTeamColour(nil, for: team) } }
                    .disabled(group.colour == nil)
                Divider()
                ForEach(TeamColour.allCases, id: \.self) { colour in
                    Button {
                        Task { await model.setTeamColour(colour, for: team) }
                    } label: {
                        Label {
                            Text(colour.title)
                        } icon: {
                            Image(nsImage: colour.swatch)
                        }
                    }
                    .disabled(group.colour == colour)
                }
            }
            Button("Move Up") {
                Task { await model.setTeamOrder(AgentGroup.moving(team, by: -1, in: order)) }
            }
            .disabled(order.first == team)
            Button("Move Down") {
                Task { await model.setTeamOrder(AgentGroup.moving(team, by: 1, in: order)) }
            }
            .disabled(order.last == team)
            Divider()
        }
        Button(isCollapsed(group) ? "Expand" : "Collapse") { toggle(group) }
        Button("Collapse All") { setAll(collapsed: true) }
        Button("Expand All") { setAll(collapsed: false) }
        if let team = group.team {
            Divider()
            Button("Rename Team…") {
                renameText = team
                renaming = team
            }
            Button("Export Team…") {
                Task { _ = await model.exportTeam(team) }
            }
        }
    }

    /// Move to Team: the teams in use, a new one (typed in the editor), or none.
    @ViewBuilder private func moveMenu(for agent: AgentProfile) -> some View {
        Menu("Move to Team") {
            ForEach(AgentGroup.teams(in: model.agents), id: \.self) { team in
                Button(team) { Task { await model.setTeam(team, for: [agent.id]) } }
                    .disabled(agent.team == team)
            }
            Divider()
            Button("No Team") { Task { await model.setTeam(nil, for: [agent.id]) } }
                .disabled(agent.team == nil)
        }
    }
}

/// A team's heading (D-080): click to collapse or expand; drag onto another heading to move it
/// there; colour and place from its right-click menu.
private struct TeamHeader: View {
    let group: AgentGroup
    let collapsed: Bool
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .rotationEffect(.degrees(collapsed ? 0 : 90))
                .foregroundStyle(.secondary)
                .frame(width: 10)
            if let colour = group.colour {
                Circle().fill(colour.color).frame(width: 8, height: 8)
            }
            Text(group.title)
            if collapsed {
                Text("\(group.agents.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(.easeInOut(duration: 0.15)) { toggle() } }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(collapsed ? "collapsed" : "expanded")
        .accessibilityAction { toggle() }
        .help(collapsed ? "Click to show this team's agents" : "Click to hide this team's agents")
    }
}

/// What a dragged team heading carries: its name, as tagged text so other drops don't match.
struct TeamDrag: Transferable {
    static let prefix = "mlx-minions-team:"
    let name: String

    struct NotATeam: Error {}

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(
            exporting: { prefix + $0.name },
            importing: { (text: String) in
                guard text.hasPrefix(prefix) else { throw NotATeam() }
                return TeamDrag(name: String(text.dropFirst(prefix.count)))
            }
        )
    }
}

extension TeamColour {
    /// The system's named colour: adapts to light and dark like Finder tags.
    var color: Color {
        switch self {
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .mint: .mint
        case .teal: .teal
        case .blue: .blue
        case .indigo: .indigo
        case .purple: .purple
        case .pink: .pink
        case .brown: .brown
        case .gray: .gray
        }
    }

    /// A filled circle for menus, which draw SF Symbols in one colour.
    var swatch: NSImage {
        let image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            NSColor(color).setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
        return image
    }
}

/// One agent in the list: its name, its team's colour, and the grants it may be given.
private struct AgentRow: View {
    let agent: AgentProfile
    var colour: TeamColour? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if let colour {
                    Circle().fill(colour.color).frame(width: 8, height: 8)
                        .accessibilityHidden(true)
                }
                Text(agent.name).font(.body.weight(.medium))
            }
            Text(
                GrantChip.allCases.filter {
                    $0.capabilities.isSubset(of: agent.allowedCapabilities)
                }
                .map(\.title).joined(separator: " · ").ifEmpty("No grants allowed")
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

/// One agent's profile: name, instructions, the grants tasks may give it.
private struct AgentEditor: View {
    @Environment(AppModel.self) private var model
    @Binding var draft: AgentDraft
    /// Called with the saved agent's id, or nil after a delete.
    let done: (UUID?) -> Void
    @State private var wizard = false
    @State private var confirmDelete = false
    @State private var improving = false
    @State private var skillNames: [String] = []
    @State private var publishedToolsets: [String] = []
    /// D-129: published toolsets, for the tool switches of the agent's toolset.
    @State private var toolsetRecords: [ToolsetRecord] = []
    /// A new agent starts with the cursor in Name.
    @FocusState private var nameFocused: Bool

    private var problems: [String] {
        draft.problems(otherNames: model.agents.filter { $0.id != draft.id }.map(\.name))
    }

    /// D-129: the tools a grant turns on, by the names agents see; with the Sandbox, also the tools
    /// of the agent's published toolset.
    private func toolNames(for group: GrantChip) -> [String] {
        let builtIn =
            ToolCatalog(toolsets: []).groups.first { $0.title == group.title }?.entries.map(\.name) ?? []
        guard group.capabilities.contains(.sandbox), let name = draft.toolset,
            let manifest = toolsetRecords.first(where: { $0.name == name && $0.state == .published })?
                .manifest
        else { return builtIn }
        return builtIn + manifest.tools.map { manifest.agentToolName($0) }
    }

    @ViewBuilder private func toolSwitches(_ names: [String]) -> some View {
        if !names.isEmpty {
            let on = names.filter { draft.isOn(tool: $0) }.count
            DisclosureGroup {
                ForEach(names, id: \.self) { name in
                    Toggle(
                        isOn: Binding(get: { draft.isOn(tool: name) }, set: { _ in draft.toggle(tool: name) })
                    ) {
                        Text(name).font(.callout.monospaced())
                    }
                    .toggleStyle(.checkbox)
                }
            } label: {
                Text(on == names.count ? "All \(names.count) tools" : "\(on) of \(names.count) tools")
                    .font(.callout)
                    .foregroundStyle(on == names.count ? Color.secondary : Color.orange)
            }
            .padding(.leading, 22)
            .tweakTag("agents.editor.grants.tools")
        }
    }

    var body: some View {
        // UAT 26 Nov: settings on the left, instructions on the right in a wide pane.
        AdaptiveForm {
            Section {
                TextField("Name", text: $draft.name)
                    .focused($nameFocused)
                    .task(id: draft.id) {
                        // AdaptiveForm's ViewThatFits places the field after this runs: a focus
                        // request made now is dropped, so wait a beat.
                        try? await Task.sleep(for: .milliseconds(150))
                        if draft.name.isEmpty { nameFocused = true }
                    }
                    .accessibilityIdentifier("agents.editor.name")
                    .tweakTag("agents.editor.name")
                TextField("Team", text: $draft.team, prompt: Text("None"))
                    .help("Groups the agent on this page, e.g. Coding or Novel Writing. It grants nothing.")
                    .accessibilityIdentifier("agents.editor.team")
                    .tweakTag("agents.editor.team")
            }
            Section {
                let options = AgentModelOptions(
                    installed: model.installedModels.map(\.id),
                    defaultModel: model.defaultModelID,
                    current: draft.model
                )
                Picker("Model", selection: $draft.model) {
                    ForEach(options.items, id: \.self) { item in
                        Text(item.label).tag(item.value)
                    }
                }
                .pickerStyle(.radioGroup)
                .accessibilityIdentifier("agents.editor.model")
                if let warning = options.warning {
                    Label(warning, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(
                        .orange
                    )
                }
                // D-081: less context than the model allows, never more.
                Picker("Context", selection: $draft.contextLimit) {
                    Text(
                        model.modelContextLimit(draft.model).map {
                            "Model's limit (\(ContextLimitChoices.label($0)))"
                        } ?? "Model's limit"
                    )
                    .tag(Int?.none)
                    ForEach(
                        ContextLimitChoices.agentChoices(
                            current: draft.contextLimit,
                            modelLimit: model.modelContextLimit(draft.model)
                        ),
                        id: \.self
                    ) {
                        size in
                        Text("\(ContextLimitChoices.label(size)) tokens").tag(Int?.some(size))
                    }
                }
                .help(
                    "The most this agent's tasks read at once. Longer tasks are compacted (older steps summarised)."
                )
                .accessibilityIdentifier("agents.editor.context")
                .tweakTag("agents.editor.context")
                if let note = ContextLimitChoices.agentNote(
                    agent: draft.contextLimit,
                    modelLimit: model.modelContextLimit(draft.model)
                ) {
                    Label(note, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
                }
            } footer: {
                // UI pass 5 Dec: modifiers go on the footer (on the Section, it lost its grouping).
                Group {
                    Text(
                        "Model profiles (Settings ▸ Models) set how each model is driven for each kind of work."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .tweakTag("agents.editor.model")
            }
            // toolsets (D-043): only published toolsets; one that has gone keeps showing so it can be cleared.
            Section {
                let names = Array(Set(publishedToolsets + [draft.toolset].compactMap { $0 })).sorted()
                Picker("Toolset", selection: $draft.toolset) {
                    Text("None").tag(String?.none)
                    ForEach(names, id: \.self) { name in
                        Text(publishedToolsets.contains(name) ? name : "\(name) (not published)").tag(
                            String?.some(name)
                        )
                    }
                }
                .pickerStyle(.radioGroup)
                .accessibilityIdentifier("agents.editor.toolset")
            } footer: {
                // UI pass 5 Dec: modifiers go on the footer (on the Section, it lost its grouping).
                Group {
                    Text(
                        "With the Sandbox, this agent's tasks run in the toolset's image and can use its tools. Toolsets are proposed by agents and published by you on the Toolsets page."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .task {
                    publishedToolsets = await model.publishedToolsetNames()
                    toolsetRecords = await model.toolsetRecords()
                }
                .tweakTag("agents.editor.toolset")
            }
            // p8-skills (RT-018): any skill on the Skills page; one that has gone keeps showing so
            // it can be cleared (a task fails rather than run without it).
            Section {
                let names = Array(Set(skillNames + draft.skills)).sorted()
                if names.isEmpty {
                    Text("No skills yet. Add them on the Skills page.").foregroundStyle(.secondary)
                }
                ForEach(names, id: \.self) { name in
                    Toggle(
                        isOn: Binding(
                            get: { draft.has(skill: name) },
                            set: { _ in draft.toggle(skill: name) }
                        )
                    ) {
                        Text(skillNames.contains(name) ? name : "\(name) (no longer exists)")
                    }
                    .disabled(!draft.has(skill: name) && draft.skills.count >= Skill.maxPerAgent)
                    .accessibilityIdentifier("agents.editor.skill.\(name)")
                }
            } header: {
                // UI pass 5 Dec: modifiers go on the header (on the Section, its header drew centred).
                Group {
                    Text("Skills")
                }
                .task { skillNames = await model.skills().map(\.name) }
                .accessibilityIdentifier("agents.editor.skills")
                .tweakTag("agents.editor.skills")
            } footer: {
                Text(
                    "The agent follows its skills' instructions and can read their files. Skills are guidance only: they grant nothing. At most \(Skill.maxPerAgent)."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Section {
                ForEach(AgentDraft.grantGroups) { group in
                    Toggle(isOn: Binding(get: { draft.allows(group) }, set: { _ in draft.toggle(group) })) {
                        Label(group.title, systemImage: group.symbol)
                    }
                    if draft.allows(group) { toolSwitches(toolNames(for: group)) }
                }
            } header: {
                // UI pass 5 Dec: modifiers go on the header (on the Section, its header drew centred).
                Group {
                    Text("Tasks may give it")
                }
                .tweakTag("agents.editor.grants")
            } footer: {
                Text(
                    "Each task still chooses which of these it gives. The model never chooses grants. Under a grant, switch off any tool this agent shouldn't have; tools that need no grant (asking you, artifacts) stay."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        } trailing: {
            Section("Instructions") {
                // UAT 30 Nov: built-in agents whose instructions improved since they were added.
                if !draft.isNew, let newer = DefaultTeam.newerInstructions(for: draft.profile()) {
                    HStack(alignment: .firstTextBaseline) {
                        Label(
                            "MLX-Minions has different built-in instructions for \(draft.name).",
                            systemImage: "arrow.triangle.2.circlepath"
                        )
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        Spacer()
                        Button("Use Built-in Instructions") { draft.instructions = newer }
                            .help(
                                "Puts the built-in instructions in the editor; nothing changes until you Save"
                            )
                            .accessibilityIdentifier("agents.editor.useBuiltIn")
                    }
                    .tweakTag("agents.editor.builtIn")
                }
                ResizableTextEditor(
                    text: $draft.instructions,
                    minHeight: 180,
                    maxHeight: 540,
                    identifier: "agents.editor.instructions"
                )
                .tweakTag("agents.editor.instructions")
                HStack {
                    Button("Draft with the Model…", systemImage: "wand.and.stars") { wizard = true }
                        .accessibilityIdentifier("agents.editor.wizard")
                    Button("Improve…", systemImage: "chart.line.uptrend.xyaxis") { improving = true }
                        .help("Measure this agent on an answer key and let the Coach propose changes")
                        .disabled(draft.isNew || draft.isChanged)
                        .accessibilityIdentifier("agents.editor.improve")
                }
            }
        } actions: {
            // UAT 2 Dec: pinned under the form, so Save stays on a 14-inch screen.
            if !draft.isNew {
                Button("Delete…", role: .destructive) { confirmDelete = true }
                    .accessibilityIdentifier("agents.editor.delete")
            }
            if let problem = problems.first, draft.isChanged {
                Text(problem).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            Button("Save") {
                Task { if await model.saveAgent(draft) { done(draft.id) } }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut("s", modifiers: .command)
            .disabled(!problems.isEmpty || !draft.isChanged)
            .accessibilityIdentifier("agents.editor.save")
        }
        // An accepted change rewrote the instructions: reload them, so Save can't put back the old ones.
        .sheet(
            isPresented: $improving,
            onDismiss: {
                if let agent = model.agents.first(where: { $0.id == draft.id }) { draft = AgentDraft(agent) }
            }
        ) {
            if let agent = model.agents.first(where: { $0.id == draft.id }) {
                ImproveAgentSheet(agent: agent)
            }
        }
        .sheet(isPresented: $wizard) {
            AgentWizardSheet(current: draft.isNew && draft.instructions.isEmpty ? nil : draft) { result in
                draft.apply(result)
            }
            .environment(model)
        }
        .confirmationDialog("Delete \(draft.name)?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                Task { if await model.deleteAgent(draft.id) { done(nil) } }
            }
        } message: {
            Text("An agent that has run tasks is kept, so its history stays readable.")
        }
        .tweakTag("agents.editor")
    }
}

/// The wizard: describe the agent, the local model drafts its name and instructions. The draft
/// goes into the editor; nothing is saved until Save.
private struct AgentWizardSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let current: AgentDraft?
    let use: (AgentWizard.Result) -> Void
    @State private var purpose = ""
    @State private var result: AgentWizard.Result?
    @State private var problem: String?
    @State private var drafting: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(current == nil ? "Draft an Agent" : "Revise \(current?.name ?? "")").font(
                .title2.weight(.semibold)
            )
            Text(
                current == nil
                    ? "Describe what the agent is for. The model on this Mac drafts a name and instructions."
                    : "Say what to change. The model revises the current profile."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            ResizableTextEditor(text: $purpose, minHeight: 80)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                .accessibilityIdentifier("wizard.purpose")
            if let result {
                GroupBox {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(result.name).font(.headline)
                        Text(result.purpose).font(.callout).foregroundStyle(.secondary)
                        ScrollView {
                            Text(result.instructions).font(.callout).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 180)
                    }
                }
                .accessibilityIdentifier("wizard.result")
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.red)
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
                    .accessibilityIdentifier("wizard.draft")
                Button("Use This") {
                    if let result { use(result) }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(result == nil)
                .accessibilityIdentifier("wizard.use")
            }
        }
        .padding(20)
        .frame(width: 560)
        .tweakTag("wizard.page")
    }

    private func draft() {
        problem = nil
        drafting = Task {
            do {
                result = try await model.draftAgent(purpose: purpose, current: current)
            } catch is CancellationError {
            } catch {
                problem = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            }
            drafting = nil
        }
    }
}

extension String {
    fileprivate func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}
