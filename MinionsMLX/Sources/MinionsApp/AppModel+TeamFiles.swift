import AppKit
import Foundation
import MinionsPresentation
import MinionsStore
import UniformTypeIdentifiers

/// starter-teams part 3 (D-094): teams as files in `<data folder>/Teams/*.json`, like themes.
/// The built-in teams are read-only; a teammate's file is checked strictly when it loads.
extension AppModel {
    static var teamsFolder: URL {
        MinionsStores.defaultDirectory().appendingPathComponent("Teams", isDirectory: true)
    }

    /// The built-in teams and the Teams folder's files, read now.
    func teamCatalog() -> TeamCatalog { TeamCatalog.load(userFolder: Self.teamsFolder) }

    func openTeamsFolder() {
        try? FileManager.default.createDirectory(at: Self.teamsFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(Self.teamsFolder)
    }

    /// Saves a team's agents (names, instructions, grants) and their task templates as a team
    /// file, in the Teams folder unless the user picks another place. Never overwrites without
    /// the save panel's own Replace confirmation. Returns a line for the page, nil if cancelled.
    func exportTeam(_ team: String) async -> String? {
        let file = TeamFile.team(named: team, agents: agents, templates: await templates())
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        try? FileManager.default.createDirectory(at: Self.teamsFolder, withIntermediateDirectories: true)
        panel.directoryURL = Self.teamsFolder
        panel.nameFieldStringValue = TeamFile.fileName(for: team)
        panel.message =
            "Saves the team's agents and task templates. Models, skills and toolsets stay on this Mac."
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            try TeamFile.encode(file).write(to: url, options: .atomic)
        } catch {
            return "Not exported: \(AppModel.message(error))"
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
        return
            "Exported \(file.agents.count) agents and \(file.tasks.count) task templates to \(url.lastPathComponent)."
    }
}
