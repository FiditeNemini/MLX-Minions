import ArgumentParser
import Foundation
import MinionsCore
import MinionsEngine
import MinionsPresentation
import MinionsStore

/// SE-004 (D-102): the training dataset of verified successes. Read-only over a data folder
/// except `mark`, which records the user's verdict (audited) the way a button would.
struct TracesCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "traces",
        abstract: "Training traces: verified successes with memory labels (list, mark, export).",
        subcommands: [List.self, Mark.self, Export.self]
    )

    struct Scope: ParsableArguments {
        @Option(help: "The MLX-Minions data folder.")
        var data: String

        @Option(help: "Only this agent's tasks (its name).")
        var agent: String?

        func stores() throws -> EngineStores {
            let folder = URL(fileURLWithPath: data, isDirectory: true).standardizedFileURL
            guard FileManager.default.fileExists(atPath: folder.path) else {
                throw ValidationError("No data folder at \(folder.path).")
            }
            return try MinionsStores.open(directory: folder)
        }

        func agentID(in stores: EngineStores) async throws -> UUID? {
            guard let agent else { return nil }
            guard
                let profile = try await stores.agents.agents().first(where: {
                    $0.name.caseInsensitiveCompare(agent) == .orderedSame
                })
            else { throw ValidationError("There is no agent named \(agent).") }
            return profile.id
        }
    }

    static func summary(_ report: TraceReport) -> String {
        let left = report.excluded.sorted { $0.key.rawValue < $1.key.rawValue }
            .map { "\($0.value) \($0.key.rawValue)" }
        return "\(report.records.count) verified trace(s)"
            + (left.isEmpty ? "" : "; left out: " + left.joined(separator: ", "))
    }

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List finished tasks with their verdict and whether they are in the dataset."
        )
        @OptionGroup var scope: Scope
        @Option(help: "How many tasks to list, newest first.")
        var limit = 50

        func run() async throws {
            let stores = try scope.stores()
            let report = try await TraceDataset.build(
                stores: stores,
                agentID: try await scope.agentID(in: stores)
            )
            for row in report.tasks.prefix(max(1, limit)) {
                let verdict = row.verdict.map { "[\($0.rawValue)] " } ?? ""
                let status = row.exclusion.map { "out: \($0.rawValue)" } ?? "IN"
                print(
                    "\(status.padding(toLength: 22, withPad: " ", startingAt: 0)) \(verdict)\(MonitorText.taskLine(row.task))"
                )
            }
            print(TracesCommand.summary(report))
        }
    }

    struct Mark: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Keep or reject a finished task as a training example, or clear the verdict."
        )
        @Option(help: "The MLX-Minions data folder.")
        var data: String
        @Argument(help: "The task's id, or the start of it.")
        var task: String
        @Flag(exclusivity: .exclusive, help: "The verdict.")
        var verdict: Choice

        enum Choice: String, EnumerableFlag {
            case keep, reject, clear
        }

        func run() async throws {
            let scope = try Scope.parse(["--data", data])
            let stores = try scope.stores()
            let id = try await MonitorCommand.resolve(task, in: SafetyMonitor(stores: stores))
            let value: TraceVerdict? =
                switch verdict {
                case .keep: .kept
                case .reject: .rejected
                case .clear: nil
                }
            do {
                try await TraceDataset.setVerdict(taskID: id, value, stores: stores)
            } catch let error as TaskStoreError {
                throw ValidationError(error.localizedDescription)
            }
            print("\(id.uuidString.prefix(8).lowercased()): \(value?.rawValue ?? "cleared")")
        }
    }

    struct Export: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Write the verified traces as chat JSON Lines for SFT (never overwrites)."
        )
        @OptionGroup var scope: Scope
        @Option(help: "The .jsonl file to create.")
        var out: String

        func run() async throws {
            let stores = try scope.stores()
            let report = try await TraceDataset.build(
                stores: stores,
                agentID: try await scope.agentID(in: stores)
            )
            let url = URL(fileURLWithPath: out)
            do {
                try await TraceDataset.write(report, to: url, audit: stores.audit)
            } catch AuditError.exportDestinationExists {
                throw ValidationError("\(url.path) already exists; choose a new file.")
            }
            print("Wrote \(url.path): " + TracesCommand.summary(report))
        }
    }
}
