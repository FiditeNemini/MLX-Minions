import ArgumentParser
import Foundation
import MinionsEngine
import MinionsPresentation
import MinionsStore

@main
struct MinionsCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "minions",
        abstract: "Minions engine tools (StubBackend). Real inference and sandboxes: minions-mlx.",
        subcommands: [
            Capabilities.self, HelpCorpusCommand.self, ThemesCommand.self, TeamCommand.self,
            ImportMinionsCommand.self, MonitorCommand.self, TracesCommand.self, DemoDataCommand.self,
        ]
    )
}

/// Regenerates the Help corpus the app ships (`HelpCorpusDocuments.swift`) from the docs in
/// `HelpCorpus.manifest`. Run from the repo root after any change to those docs; `--check` fails
/// when the embedded copy is stale (Scripts/validate.sh runs it).
struct HelpCorpusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "help-corpus",
        abstract: "Regenerate (or --check) the documentation embedded for Help ▸ Ask."
    )

    @Flag(help: "Fail if the embedded corpus differs from the docs instead of rewriting it.")
    var check = false

    func run() throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let output = root.appendingPathComponent("Sources/MinionsPresentation/Help/HelpCorpusDocuments.swift")
        do {
            print(try HelpCorpus.regenerate(root: root, output: output, check: check))
        } catch {
            throw ValidationError("\(error.localizedDescription)")
        }
    }
}

struct Capabilities: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show the active backend and its tools.")

    func run() async throws {
        let caps = MinionsEngine(backend: StubBackend(), stores: try MinionsStores.inMemory()).capabilities
        print("backend: \(caps.backend)")
        print("model:   \(caps.model)")
        print("sandbox: \(caps.sandboxRuntime)")
        print("tools:   \(caps.tools.joined(separator: ", "))")
    }
}

/// Embeds `themes/*.json` (the built-in themes) into the app; `--check` fails when stale or when
/// a theme doesn't read cleanly or fails the legibility checks.
struct ThemesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "themes",
        abstract: "Embed (or --check) the built-in themes from themes/*.json."
    )

    @Flag(help: "Fail if the embedded themes differ from themes/*.json instead of rewriting them.")
    var check = false

    func run() throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        do { print(try ThemeEmbedding.regenerate(root: root, check: check)) } catch {
            throw ValidationError("\(error)")
        }
    }
}

/// agent-team (D-043): lists the default team, or prints one member's instructions (for
/// `minions-mlx task run --agent <name> --instructions "$(swift run -q minions team <name>)"`).
struct TeamCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "team",
        abstract: "List the default agent team, or print one agent's instructions."
    )

    @Argument(help: "An agent of the team, e.g. Coder.")
    var name: String?

    func run() throws {
        guard let name else {
            for agent in DefaultTeam.agents {
                let grants = agent.allowedCapabilities.map(\.rawValue).sorted().joined(separator: ", ")
                print("\(agent.name): \(grants)")
            }
            return
        }
        guard let agent = DefaultTeam.agents.first(where: { $0.name.lowercased() == name.lowercased() })
        else {
            throw ValidationError("No team member is called \(name).")
        }
        print(agent.instructions)
    }
}

/// p9-import (OP-010): Minions' agents, templates, schedules (paused) and finished tasks into an
/// MLX-Minions data folder. Minions' database is read from a copy, never in place.
struct ImportMinionsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "import-minions",
        abstract: "Import agents, templates, schedules (paused) and finished tasks from Minions."
    )

    @Option(help: "The MLX-Minions data folder to import into.")
    var data: String

    @Option(help: "The Minions data folder (default: ~/Library/Application Support/local.minions.desktop).")
    var from: String?

    func run() async throws {
        let target = URL(fileURLWithPath: data, isDirectory: true).standardizedFileURL
        guard target.path != MinionsStores.defaultDirectory(environment: [:]).standardizedFileURL.path else {
            throw ValidationError(
                "--data cannot be the app's own data folder while it may be open; use the app's Backup page."
            )
        }
        let source = try MinionsSourceReader.read(
            folder: from.map { URL(fileURLWithPath: $0, isDirectory: true) }
                ?? MinionsSourceReader.defaultFolder
        )
        let stores = try MinionsStores.open(directory: target)
        let report = try await MinionsImport.run(source, into: stores)
        print(report.summary)
        for note in report.notes { print("- \(note)") }
    }
}
