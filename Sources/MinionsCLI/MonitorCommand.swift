import ArgumentParser
import Foundation
import MinionsCore
import MinionsEngine
import MinionsPresentation
import MinionsStore

/// The Safety Monitor from a terminal (D-067): read-only over a data folder, like the window.
/// Everything printed from a task passes `MonitorText.terminalSafe`.
struct MonitorCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "monitor",
        abstract: "Read tasks in full detail: risk flags, search, one task's timeline, training export.",
        subcommands: [Flags.self, Search.self, Show.self, Export.self]
    )

    struct DataFolder: ParsableArguments {
        @Option(help: "The MLX-Minions data folder.")
        var data: String

        func monitor() throws -> SafetyMonitor {
            let folder = URL(fileURLWithPath: data, isDirectory: true).standardizedFileURL
            guard FileManager.default.fileExists(atPath: folder.path) else {
                throw ValidationError("No data folder at \(folder.path).")
            }
            return SafetyMonitor(stores: try MinionsStores.open(directory: folder))
        }
    }

    /// Flagged tasks, newest first.
    struct Flags: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List flagged tasks, newest first.")
        @OptionGroup var folder: DataFolder
        @Option(help: "How many of the newest tasks to look through.")
        var limit = 200
        @Flag(help: "Only tasks with a high flag.")
        var high = false

        func run() async throws {
            let monitor = try folder.monitor()
            var found = 0
            for task in try await monitor.stores.tasks.tasks(state: nil, agentID: nil).prefix(max(1, limit)) {
                guard let timeline = try await monitor.timeline(taskID: task.id) else { continue }
                let flags = timeline.flags.filter { !high || $0.severity == .high }
                guard !flags.isEmpty else { continue }
                found += 1
                print(MonitorText.taskLine(task))
                for line in MonitorText.flagLines(flags) { print("  " + line) }
            }
            if found == 0 { print("No flagged tasks.") }
        }
    }

    struct Search: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Find tasks by words in the request, answer, steps or tool names."
        )
        @OptionGroup var folder: DataFolder
        @Argument(help: "The text to find (literal, case-insensitive).")
        var text: String

        func run() async throws {
            let monitor = try folder.monitor()
            let ids = try await monitor.search(text)
            for id in ids {
                if let task = try await monitor.stores.tasks.task(id: id) {
                    print(MonitorText.taskLine(task))
                }
            }
            if ids.isEmpty { print("No matches.") }
        }
    }

    struct Show: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print one task's full timeline.")
        @OptionGroup var folder: DataFolder
        @Argument(help: "The task's id, or the start of it.")
        var task: String
        @Option(help: "Characters shown per entry.")
        var limit = 2_000

        func run() async throws {
            let monitor = try folder.monitor()
            let id = try await MonitorCommand.resolve(task, in: monitor)
            guard let timeline = try await monitor.timeline(taskID: id) else {
                throw ValidationError("No task \(task).")
            }
            print(MonitorText.timeline(timeline, limit: max(80, limit)))
        }
    }

    struct Export: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Write tasks as JSON Lines for training, one line per model turn (never overwrites)."
        )
        @OptionGroup var folder: DataFolder
        @Option(help: "The .jsonl file to create.")
        var out: String
        @Option(name: .customLong("task"), help: "A task id or prefix (repeatable; default: every task).")
        var tasks: [String] = []

        func run() async throws {
            let monitor = try folder.monitor()
            var ids: [UUID] = []
            if tasks.isEmpty {
                // Oldest first, so the file reads in the order the work happened.
                ids = try await monitor.stores.tasks.tasks(state: nil, agentID: nil).reversed().map(\.id)
            } else {
                for prefix in tasks { ids.append(try await MonitorCommand.resolve(prefix, in: monitor)) }
            }
            let url = URL(fileURLWithPath: out)
            let lines = try await monitor.exportTraining(taskIDs: ids, to: url)
            print("Wrote \(lines) turn(s) from \(ids.count) task(s) to \(url.path).")
        }
    }

    /// A full id, or a unique prefix of one.
    static func resolve(_ text: String, in monitor: SafetyMonitor) async throws -> UUID {
        if let id = UUID(uuidString: text) { return id }
        let prefix = text.lowercased()
        guard prefix.count >= 4 else { throw ValidationError("Give at least 4 characters of the task id.") }
        let matches = try await monitor.stores.tasks.tasks(state: nil, agentID: nil)
            .filter { $0.id.uuidString.lowercased().hasPrefix(prefix) }
        guard matches.count == 1, let match = matches.first else {
            throw ValidationError(
                matches.isEmpty ? "No task starts with \(text)." : "\(text) matches several tasks."
            )
        }
        return match.id
    }
}
