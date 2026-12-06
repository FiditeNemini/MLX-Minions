import MinionsCore
import MinionsPresentation
import SwiftUI

/// starter-teams (D-093): pick ready-made teams to add, with what each can do. Used in Setup
/// (optional) and in Backup ▸ Starter Content. Adds only agents and task templates whose names
/// aren't taken; nothing is added until Add Selected.
struct StarterTeamsPicker: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    /// Shown in a sheet: a Done button closes it.
    var onDone: (() -> Void)? = nil
    @State private var selected: Set<String> = []
    @State private var catalog = TeamCatalog.empty
    @State private var outcome: String?
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(spacing: 0) {
                ForEach(catalog.all) { team in
                    row(team)
                    if team.id != catalog.all.last?.id { Divider() }
                }
            }
            .background(theme.well, in: RoundedRectangle(cornerRadius: max(theme.cornerRadius, 8)))
            .tweakTag("starterTeams.list")
            ForEach(catalog.problems, id: \.fileName) { problem in
                Label("\(problem.fileName): \(problem.message)", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Open Teams Folder", systemImage: "folder") { model.openTeamsFolder() }
                    .help("Put a teammate's team file here, then Reload")
                    .accessibilityIdentifier("starterTeams.openFolder")
                Button("Reload", systemImage: "arrow.clockwise") { reload() }
                    .accessibilityIdentifier("starterTeams.reload")
            }
            .buttonStyle(.borderless)
            .font(.callout)
            .tweakTag("starterTeams.folder")
            HStack {
                Text(
                    "Each agent holds only the access its job needs, and you choose what each task may use. Only researchers can be given the web."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 12)
                if let outcome {
                    Text(outcome)
                        .font(.callout)
                        .accessibilityIdentifier("starterTeams.outcome")
                        .tweakTag("starterTeams.outcome")
                }
                if working { ProgressView().controlSize(.small) }
                if let onDone {
                    Button("Done", action: onDone)
                        .keyboardShortcut(.cancelAction)
                }
                Button("Add Selected") { add() }
                    .buttonStyle(.borderedProminent)
                    .disabled(selected.isEmpty || working)
                    .accessibilityIdentifier("starterTeams.add")
                    .tweakTag("starterTeams.add")
            }
        }
        .tweakTag("starterTeams.picker")
        .onAppear { reload() }
    }

    private func reload() {
        catalog = model.teamCatalog()
        let names = Set(catalog.all.map(\.id))
        selected = selected.intersection(names)
    }

    private func row(_ team: TeamTemplate) -> some View {
        let missing = team.missing(from: model.agents)
        let added = missing.isEmpty
        return Toggle(
            isOn: Binding(
                get: { selected.contains(team.id) },
                set: { on in
                    if on { selected.insert(team.id) } else { selected.remove(team.id) }
                }
            )
        ) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(team.name).font(.headline)
                    if added {
                        Text("Added").font(.caption).foregroundStyle(.secondary)
                    }
                    if let file = team.fileName {
                        Text("From \(file)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(team.summary)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(team.agents.map(\.name).joined(separator: " · "))
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    ForEach(team.grantChips) { chip in
                        Label(chip.title, systemImage: chip.symbol)
                    }
                    if !team.tasks.isEmpty {
                        Label(
                            "\(team.tasks.count) task template\(team.tasks.count == 1 ? "" : "s")",
                            systemImage: "doc.on.doc"
                        )
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .help("The most access any member can be given")
            }
            .padding(.leading, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.checkbox)
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(added)
        .help(
            added
                ? "You already have every agent in this team"
                : "Adds " + missing.map(\.name).joined(separator: ", ")
        )
        .padding(12)
        .accessibilityIdentifier("starterTeams.team.\(team.id)")
    }

    private func add() {
        let teams = catalog.all.filter { selected.contains($0.id) }
        working = true
        Task {
            outcome = await model.addStarterTeams(teams)
            selected = []
            working = false
        }
    }
}

/// The picker in a sheet: Backup ▸ Add Starter Teams… and Agents ▸ Add Team ▸ More Teams….
struct StarterTeamsSheet: View {
    let close: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Add Starter Teams").font(.title2.weight(.semibold))
                Text("Agents and task templates whose names you already use are skipped.")
                    .foregroundStyle(.secondary)
                StarterTeamsPicker(onDone: close)
            }
            .padding(20)
        }
        .frame(minWidth: 640, idealWidth: 720, minHeight: 520, idealHeight: 680)
        .tweakTag("starterTeams.sheet")
    }
}
