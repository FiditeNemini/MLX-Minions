import MinionsPresentation
import SwiftUI

/// Setup (p6-firstrun, OP-001): the first-run checklist. Opens on the first launch; always on
/// the sidebar after. Every check reads the Mac again on Check Again, so setup can stop anywhere.
struct SetupScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var showTeams = false

    var body: some View {
        let setup = model.setup
        let checklist = setup.checklist
        let first = !setup.isDone
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    if first {
                        Text("Welcome to MLX-Minions")
                            .font(.largeTitle.weight(.semibold))
                            .fontDesign(theme.headingDesign)
                            .tweakTag("setup.header.title")
                    }
                    Text(
                        "MLX-Minions checks this Mac and fixes what is missing, one step at a time. You can leave and come back: every check reads the current state."
                    )
                    .foregroundStyle(.secondary)
                    .tweakTag("setup.header.subtitle")
                }

                VStack(spacing: 0) {
                    ForEach(checklist.checks) { check in
                        SetupCheckRow(check: check) { setup.perform($0) }
                        if check.id != checklist.checks.last?.id { Divider() }
                    }
                }
                .background(theme.well, in: RoundedRectangle(cornerRadius: max(theme.cornerRadius, 8)))
                .tweakTag("setup.checks")

                TeamModelsSection()

                DisclosureGroup(isExpanded: $showTeams) {
                    StarterTeamsPicker().padding(.top, 8)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Starter teams").font(.headline)
                            Text("Optional").font(.caption).foregroundStyle(.secondary)
                        }
                        Text(
                            "Ready-made agents for research, data, documents, writing, code review, product, marketing, learning, productivity, translation, infrastructure and security (advisory). You can add them later from Agents ▸ Add Team."
                        )
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityIdentifier("setup.starterTeams")
                .tweakTag("setup.starterTeams")

                Text("Models folder: \(setup.store.root.path)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .tweakTag("setup.modelsFolder")
            }
            .readingColumn()
        }
        // UAT 2 Dec: pinned, so the finish button stays on a 14-inch screen while the starter
        // teams list is open.
        .pinnedActions {
            Button(checklist.finishLabel) {
                setup.isDone = true
                model.screen = .dashboard
            }
            .buttonStyle(.borderedProminent)
            .disabled(!checklist.canFinish)
            .accessibilityIdentifier("setup.finish")
            .tweakTag("setup.finish")
            if first {
                Button("Skip for Now") {
                    setup.isDone = true
                    model.screen = .dashboard
                }
                .buttonStyle(.bordered)
                .help("Setup stays in the sidebar under System")
                .accessibilityIdentifier("setup.skip")
                .tweakTag("setup.skip")
            }
            Spacer()
        }
        .toolbar {
            ToolbarItem {
                Button {
                    Task { await setup.refresh() }
                } label: {
                    Label("Check Again", systemImage: "arrow.clockwise")
                }
                .help("Read this Mac's state again")
                .accessibilityIdentifier("setup.checkAgain")
                .tweakTag("setup.toolbar.checkAgain")
            }
        }
        .task { await setup.refresh() }
        .onAppear { if !model.setup.isDone { showTeams = true } }
        .accessibilityIdentifier("setup.page")
        .tweakTag("setup.page")
    }
}

private struct SetupCheckRow: View {
    let check: SetupCheck
    let perform: (SetupAction) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                if check.working {
                    ProgressView().controlSize(.small)
                } else if check.ok {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        .accessibilityLabel("Done")
                } else {
                    Image(systemName: check.required ? "exclamationmark.circle.fill" : "circle.dashed")
                        .foregroundStyle(check.required ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                        .accessibilityLabel(check.required ? "Needs attention" : "Optional")
                }
            }
            .font(.title3)
            .frame(width: 22, height: 22)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(check.title).font(.headline)
                    if !check.required {
                        Text("Optional").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(check.detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .monospacedDigit()
                    .accessibilityIdentifier("setup.\(check.id.rawValue).detail")
                if let progress = check.progress {
                    ProgressView(value: progress)
                        .accessibilityIdentifier("setup.\(check.id.rawValue).progress")
                }
            }
            Spacer(minLength: 12)
            if let action = check.action, let label = check.actionLabel {
                Button(label) { perform(action) }
                    .accessibilityIdentifier("setup.\(check.id.rawValue).action")
            }
        }
        .padding(14)
        .tweakTag("setup.check.\(check.id.rawValue)")
    }
}
