import AppKit
import Foundation
import MinionsPresentation
import MinionsStore
import SwiftUI
import UniformTypeIdentifiers

/// p8-backup (OP-003): Back Up… to a zip; Restore… from one, applied at the next launch with the
/// current data kept beside it.
extension AppModel {
    /// Zips a backup of the data folder to `url`. Returns a line for the page.
    func backUp(to url: URL) async -> String {
        let data = MinionsStores.defaultDirectory()
        return await Task.detached {
            let work = FileManager.default.temporaryDirectory.appendingPathComponent(
                "mlx-minions-backup-\(UUID())"
            )
            defer { try? FileManager.default.removeItem(at: work) }
            do {
                let folder = work.appendingPathComponent("MLX-Minions Backup")
                let manifest = try Backup.write(dataDirectory: data, to: folder)
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                }
                try Self.ditto(["-c", "-k", "--keepParent", folder.path, url.path])
                return
                    "Backed up \(manifest.agents) agents, \(manifest.tasks) tasks and \(manifest.artifacts) artifacts to \(url.lastPathComponent). Passwords and keys in the Keychain are not included."
            } catch {
                return "Not backed up: \(AppModel.message(error))"
            }
        }.value
    }

    /// Unzips and checks `url`, then stages it. Returns the manifest, or why not.
    func stageRestore(from url: URL) async -> Result<Backup.Manifest, Backup.Problem> {
        let data = MinionsStores.defaultDirectory()
        return await Task.detached {
            let work = FileManager.default.temporaryDirectory.appendingPathComponent(
                "mlx-minions-restore-\(UUID())"
            )
            defer { try? FileManager.default.removeItem(at: work) }
            do {
                try Self.ditto(["-x", "-k", url.path, work.path])
                // The manifest is at the top or one folder down (the zip keeps its folder).
                let top =
                    (try? FileManager.default.contentsOfDirectory(at: work, includingPropertiesForKeys: nil))
                    ?? []
                guard
                    let folder = ([work] + top).first(where: {
                        FileManager.default.fileExists(
                            atPath: $0.appendingPathComponent(Backup.manifestName).path
                        )
                    })
                else { return .failure(Backup.Problem("This zip isn't an MLX-Minions backup.")) }
                let manifest = try Backup.check(folder)
                try Backup.stageRestore(from: folder, dataDirectory: data)
                return .success(manifest)
            } catch let problem as Backup.Problem {
                return .failure(problem)
            } catch {
                return .failure(Backup.Problem(AppModel.message(error)))
            }
        }.value
    }

    /// p8-reset: the default team (names not taken) and the starter templates (names not taken).
    func addStarterContent() async -> String {
        await addDefaultTeam()
        let existing = Set(await templates().map { $0.name.lowercased() })
        var added = 0
        for template in DemoSeed.templates(for: agents) where !existing.contains(template.name.lowercased()) {
            if await saveTemplate(template) == nil { added += 1 }
        }
        return "Added the default team and \(added) starter template\(added == 1 ? "" : "s")."
    }

    nonisolated static func ditto(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Backup.Problem("ditto failed (\(process.terminationStatus)).")
        }
    }
}

struct BackupScreen: View {
    @Environment(AppModel.self) private var model
    @State private var outcome: String?
    @State private var working = false
    @State private var staged: Backup.Manifest?
    @State private var problem: String?
    @State private var resetPending = false
    @State private var pickingTeams = false

    var body: some View {
        Form {
            Section("Back up") {
                Text(
                    "Saves a zip with your agents, tasks, messages, artifacts, templates, answer keys, toolsets and your own themes. Not included: preferences macOS keeps for the app (theme choice, web access, models settings), downloaded models, and passwords or keys in the Keychain. You can keep working while it runs."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Back Up…", systemImage: "externaldrive.badge.plus") { backUp() }
                        .disabled(working)
                        .accessibilityIdentifier("backup.backUp")
                    if working { ProgressView().controlSize(.small) }
                }
                if let outcome { Text(outcome).font(.callout).accessibilityIdentifier("backup.outcome") }
            }
            Section("Restore") {
                Text(
                    "Replaces everything in the data folder with a backup, the next time MLX-Minions opens. What is there now is kept beside it in a folder named \u{201C}… before restore …\u{201D}, never deleted. The backup is checked first."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                Button("Restore…", systemImage: "externaldrive.badge.timemachine") { restore() }
                    .disabled(working)
                    .accessibilityIdentifier("backup.restore")
                if let problem { Text(problem).font(.callout).foregroundStyle(.red) }
                if let staged {
                    Label(
                        "Ready to restore the backup of \(staged.createdAt.formatted(date: .abbreviated, time: .shortened)): \(staged.agents) agents, \(staged.tasks) tasks, \(staged.artifacts) artifacts. Quit and reopen MLX-Minions to finish.",
                        systemImage: "clock.arrow.circlepath"
                    )
                    .font(.callout)
                    Button("Quit Now") { NSApp.terminate(nil) }
                }
            }
            Section("Import from Minions") { MinionsImportSection() }
            Section("Start fresh") {
                Text(
                    "Reset MLX-Minions moves the whole data folder to the Trash the next time it opens (you can put it back from there) and starts empty. Models and the app's preferences stay. Back up first if you might want it again."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                HStack {
                    if resetPending {
                        Label("Reset at the next launch.", systemImage: "arrow.counterclockwise")
                        Button("Cancel Reset") {
                            Backup.cancelReset(dataDirectory: MinionsStores.defaultDirectory())
                            resetPending = false
                        }
                        Button("Quit Now") { NSApp.terminate(nil) }
                    } else {
                        Button("Reset MLX-Minions…", role: .destructive) { reset() }
                            .accessibilityIdentifier("backup.reset")
                    }
                    Spacer()
                    Button("Add Starter Teams…") { pickingTeams = true }
                        .help("Choose ready-made teams of agents, with task templates to start from")
                        .accessibilityIdentifier("backup.starterTeams")
                    Button("Add Starter Content") {
                        Task { outcome = await model.addStarterContent() }
                    }
                    .help("The default agent team and a few templates to start from")
                    .accessibilityIdentifier("backup.starter")
                }
            }
        }
        .formStyle(.grouped)
        .formColumn()
        .padding()
        .onAppear { resetPending = Backup.hasPendingReset(dataDirectory: MinionsStores.defaultDirectory()) }
        .sheet(isPresented: $pickingTeams) { StarterTeamsSheet { pickingTeams = false } }
        .tweakTag("backup.page")
    }

    private func backUp() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue =
            "MLX-Minions Backup \(Date().formatted(.iso8601.year().month().day())).zip"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        working = true
        Task {
            outcome = await model.backUp(to: url)
            working = false
        }
    }

    private func reset() {
        let alert = NSAlert()
        alert.messageText = "Reset MLX-Minions?"
        alert.informativeText =
            "The next time MLX-Minions opens, all agents, tasks, artifacts, templates, toolsets and themes move to the Trash and it starts empty. You can put the folder back from the Trash."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Reset at Next Launch")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try Backup.stageReset(dataDirectory: MinionsStores.defaultDirectory())
            resetPending = true
            staged = nil
        } catch {
            problem = AppModel.message(error)
        }
    }

    private func restore() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.zip]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let alert = NSAlert()
        alert.messageText = "Restore from \(url.lastPathComponent)?"
        alert.informativeText =
            "When MLX-Minions next opens, the backup replaces your current data. Your current data is kept beside it, not deleted."
        alert.addButton(withTitle: "Restore at Next Launch")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        working = true
        problem = nil
        Task {
            switch await model.stageRestore(from: url) {
            case .success(let manifest): staged = manifest
            case .failure(let why): problem = why.message
            }
            working = false
        }
    }
}
