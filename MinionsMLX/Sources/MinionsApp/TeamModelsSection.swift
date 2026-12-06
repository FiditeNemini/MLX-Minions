import MinionsEngine
import MinionsPresentation
import SwiftUI

/// hf-onboarding: Setup's list of the team's recommended models, with a Hugging Face token field
/// and a Download / Pause button per model. Pick by memory: each row says what it suggests.
struct TeamModelsSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var token = ""

    var body: some View {
        let setup = model.setup
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Team models").font(.headline)
                Text(
                    "The models MLX-Minions is tuned for, from the team's private Hugging Face repo. This Mac has \(setup.memoryGB) GB of memory; choose the ones that fit."
                )
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            .tweakTag("setup.team.header")

            tokenRow(setup)

            VStack(spacing: 0) {
                ForEach(setup.recommended) { entry in
                    TeamModelRow(entry: entry, memoryGB: setup.memoryGB)
                    if entry.id != setup.recommended.last?.id { Divider() }
                }
            }
            .background(theme.well, in: RoundedRectangle(cornerRadius: max(theme.cornerRadius, 8)))
            .tweakTag("setup.team.models")
        }
    }

    @ViewBuilder private func tokenRow(_ setup: SetupModel) -> some View {
        HStack(spacing: 8) {
            if setup.hasToken {
                Label("Hugging Face token saved in the Keychain", systemImage: "key.fill")
                    .font(.callout)
                Spacer()
                Button("Remove Token") { setup.removeToken() }
                    .tweakTag("setup.team.token.remove")
            } else {
                SecureField("Hugging Face read token (hf_…)", text: $token)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 360)
                    .onSubmit { save(setup) }
                    .tweakTag("setup.team.token.field")
                Button("Save Token") { save(setup) }
                    .disabled(token.trimmingCharacters(in: .whitespaces).isEmpty)
                    .tweakTag("setup.team.token.save")
            }
        }
        if let problem = setup.tokenProblem {
            Text(problem).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func save(_ setup: SetupModel) {
        setup.saveToken(token)
        token = ""
    }
}

private struct TeamModelRow: View {
    @Environment(AppModel.self) private var model
    let entry: RecommendedModels.Entry
    let memoryGB: Int

    var body: some View {
        let setup = model.setup
        let status = setup.teamStatus[entry.id]
        let download = setup.teamDownloads[entry.id] ?? .idle
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(entry.title).font(.headline)
                    if entry.seesImages {
                        Image(systemName: "photo").font(.caption).foregroundStyle(.secondary)
                            .help("Sees images")
                    }
                }
                Text(
                    "\(entry.role) · \(Self.size(entry.manifest.totalSize)) · suggests \(entry.suggestedMemoryGB) GB of memory"
                )
                .font(.caption).foregroundStyle(.secondary)
                if memoryGB < entry.suggestedMemoryGB {
                    Label(
                        "Likely too big for this Mac (\(memoryGB) GB).",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .symbolRenderingMode(.multicolor)
                    .font(.caption)
                }
                detail(status: status, download: download)
            }
            Spacer()
            action(status: status, download: download, setup: setup)
        }
        .padding(12)
        .tweakTag("setup.team.model")
    }

    @ViewBuilder private func detail(status: ModelStatus?, download: ModelDownload) -> some View {
        switch download {
        case .running(let progress, _):
            if let progress, progress.totalBytes > 0 {
                ProgressView(value: Double(progress.doneBytes), total: Double(progress.totalBytes))
                    .frame(maxWidth: 260)
            } else {
                Text("Starting…").font(.caption).foregroundStyle(.secondary)
            }
        case .failed(let why):
            Text(why).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .idle:
            if case .partial(let bytes, let of) = status {
                Text("Paused at \(Self.size(bytes)) of \(Self.size(of))").font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func action(status: ModelStatus?, download: ModelDownload, setup: SetupModel)
        -> some View
    {
        if download.isRunning {
            Button("Pause") { setup.pauseTeam(entry.id) }
        } else if status == .installed {
            Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(.secondary)
        } else {
            let resume = if case .partial = status { true } else { false }
            Button(resume ? "Resume" : "Download") { setup.downloadTeam(entry) }
                .disabled(!setup.hasToken)
                .help(setup.hasToken ? "" : "Save a Hugging Face token first")
        }
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
