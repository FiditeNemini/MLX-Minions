import MinionsCore
import MinionsPresentation
import SwiftUI

/// D-125 (user 5 Dec: no two project names for the same project). Where a project name is typed
/// (the composer, Move to Project): the existing projects to pick from, and under the field what
/// the typed name will do — file under an existing project, a "did you mean", or a new project.
struct ProjectNameField: View {
    @Environment(AppModel.self) private var model
    @Binding var name: String
    var prompt = "Project (optional)"
    /// A project left out of the matching (the one being renamed).
    var excluding: String?
    var onSubmit: () -> Void = {}

    var body: some View {
        let projects = model.tasks.projects.filter { $0 != excluding }
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                TextField(prompt, text: $name)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(onSubmit)
                    .accessibilityIdentifier("project.name")
                if !projects.isEmpty {
                    Menu("Existing") {
                        ForEach(projects, id: \.self) { existing in
                            Button(existing) { name = existing }
                        }
                    }
                    .fixedSize()
                    .accessibilityIdentifier("project.existing")
                }
            }
            note(ProjectNames.resolve(name, among: projects))
                .font(.caption)
                .tweakTag("project.match")
        }
    }

    @ViewBuilder private func note(_ resolution: ProjectNames.Resolution) -> some View {
        switch resolution {
        case .none:
            EmptyView()
        case .existing(let same):
            if same != name.trimmingCharacters(in: .whitespacesAndNewlines) {
                Label("Files under the existing project \u{201C}\(same)\u{201D}.", systemImage: "folder")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("project.match.existing")
            }
        case .similar(_, let close):
            HStack(spacing: 6) {
                Label("Did you mean", systemImage: "questionmark.folder")
                    .foregroundStyle(.orange)
                ForEach(close.prefix(3), id: \.self) { candidate in
                    Button("\u{201C}\(candidate)\u{201D}") { name = candidate }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("project.match.use")
                }
                Text("? Otherwise it's a new project.").foregroundStyle(.secondary)
            }
        case .new:
            if !model.tasks.projects.isEmpty {
                Label("A new project.", systemImage: "folder.badge.plus")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// D-125: every project with its tasks; rename, merge and remove, with likely duplicates first.
struct ManageProjectsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<String> = []
    @State private var renaming: String?
    @State private var merging: [String]?
    @State private var removing: String?
    @State private var problem: String?

    var body: some View {
        let projects = model.tasks.projects
        let counts = model.projectTaskCounts
        let duplicates = ProjectNames.likelyDuplicates(projects)
        VStack(alignment: .leading, spacing: 0) {
            Text("Projects").font(.title3.weight(.semibold)).padding([.horizontal, .top], 20)
            Text(
                "A project is a label on tasks. Merge spellings of the same project so its tasks list together."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 20)
            .padding(.bottom, 8)
            List(selection: $selection) {
                if !duplicates.isEmpty {
                    Section("Look Like the Same Project") {
                        ForEach(duplicates, id: \.self) { group in
                            let keeper = ProjectNames.keeper(of: group, counts: counts) ?? group[0]
                            HStack {
                                Text(group.map { "\u{201C}\($0)\u{201D}" }.joined(separator: ", "))
                                    .lineLimit(2)
                                Spacer()
                                Button("Merge into \u{201C}\(keeper)\u{201D}") { merge(group, into: keeper) }
                                    .accessibilityIdentifier("projects.mergeSuggested")
                            }
                            .selectionDisabled()
                        }
                    }
                    .tweakTag("projects.duplicates")
                }
                Section("All Projects") {
                    ForEach(projects, id: \.self) { name in
                        let filed = model.tasks.tasks.filter { $0.project == name }
                        let active = filed.filter { !$0.state.isTerminal }.count
                        HStack {
                            Label(name, systemImage: "folder").lineLimit(1)
                            Spacer()
                            Text(
                                "\(filed.count) task\(filed.count == 1 ? "" : "s")"
                                    + (active > 0 ? " · \(active) active" : "")
                            )
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        }
                        .tag(name)
                        .contextMenu {
                            Button("Rename…") { renaming = name }
                            Button("Remove from Its Tasks…", role: .destructive) { removing = name }
                        }
                    }
                }
                .tweakTag("projects.list")
            }
            .overlay {
                if projects.isEmpty {
                    ContentUnavailableView(
                        "No Projects",
                        systemImage: "folder",
                        description: Text(
                            "File a task under a project from the composer or the task's header."
                        )
                    )
                }
            }
            if let problem {
                Text(problem).font(.caption).foregroundStyle(.red).padding(.horizontal, 20).padding(.top, 6)
            }
            ActionBar {
                Button("Rename…") { renaming = selection.first }
                    .disabled(selection.count != 1)
                    .accessibilityIdentifier("projects.rename")
                Button("Merge…") { merging = selection.sorted() }
                    .disabled(selection.count < 2)
                    .help("File the selected projects' tasks under one of them")
                    .accessibilityIdentifier("projects.merge")
                Button("Remove…", role: .destructive) { removing = selection.first }
                    .disabled(selection.count != 1)
                    .help("Take the project off its tasks; the tasks are kept")
                    .accessibilityIdentifier("projects.remove")
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .frame(width: 560, height: 520)
        .sheet(
            item: Binding(get: { renaming.map(ProjectSheet.Purpose.rename) }, set: { _ in renaming = nil })
        ) {
            purpose in
            ProjectSheet(purpose: purpose) { _ in selection = [] }.environment(model)
        }
        .confirmationDialog(
            "Merge \(merging?.count ?? 0) projects into one?",
            isPresented: Binding(get: { merging != nil }, set: { if !$0 { merging = nil } })
        ) {
            ForEach(merging ?? [], id: \.self) { keeper in
                Button("Keep \u{201C}\(keeper)\u{201D}") { merge(merging ?? [], into: keeper) }
            }
        } message: {
            Text("Every task in the other projects is filed under the one you keep.")
        }
        .confirmationDialog(
            "Remove \u{201C}\(removing ?? "")\u{201D} from its tasks?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })
        ) {
            Button("Remove", role: .destructive) {
                let name = removing
                removing = nil
                Task { problem = await model.renameProject(name ?? "", to: nil) }
            }
        } message: {
            Text("The tasks are kept, under No Project.")
        }
        .tweakTag("projects.sheet")
    }

    private func merge(_ names: [String], into keeper: String) {
        merging = nil
        selection = []
        Task { problem = await model.mergeProjects(names, into: keeper) }
    }
}
