import Foundation
import MinionsCore
import MinionsTelemetry

// ST-001: the agent's tools over its task's offline sandbox, each behind the `sandbox` grant (the
// registry enforces it). `run_command` runs the sandbox's own shell, never the host's: the script
// is one argv element of `/bin/sh -c` inside the container. `write_file` writes into the sandbox's
// copy of the workspace. Nothing here reads or changes a host file; if the runtime is unavailable
// the tool says so and nothing runs anywhere else.

public enum SandboxTools {
    public static func all(sessions: SandboxSessions) -> [any ToolHandler] {
        [RunCommandTool(sessions: sessions), WriteFileTool(sessions: sessions)]
    }

    /// Largest script `run_command` accepts.
    static let maxCommandBytes = 32 * 1024
    /// Bytes of each output stream handed back to the model (the loop caps a result at 64 KiB).
    static let outputBytes = 24 * 1024
    /// Largest file `write_file` writes: Minions' per-file limit for the isolated copy.
    static let maxWriteBytes = WorkspaceSnapshot.maxFileBytes

    /// Opens the task's sandbox, or the text of the failure for the model. Cancellation is
    /// rethrown: the task is ending.
    static func open(_ sessions: SandboxSessions, _ context: ToolContext) async throws
        -> Result<SandboxSessions.Opened, PathRefusal>
    {
        do {
            return .success(
                try await sessions.open(
                    taskID: context.task.id,
                    workspace: context.workspace,
                    image: context.toolset.flatMap(\.sandboxImage)
                )
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as MinionsError {
            guard case .sandboxUnavailable = error else { throw error }
            return .failure(
                "\(error.localizedDescription) Nothing was run. The sandbox tools cannot be used in this task; do not retry."
            )
        } catch let error as SandboxError {
            return .failure("\(error.localizedDescription) Nothing was run.")
        }
    }

    static func withNotice(_ start: SandboxSessions.Start?, _ text: String) -> String {
        start.map { "[\($0.notice)]\n" + text } ?? text
    }
}

struct RunCommandTool: ToolHandler {
    let sessions: SandboxSessions

    var spec: ToolSpec { BuiltinTools.spec("run_command") }

    private struct Args: Decodable {
        var command: String
        var timeoutSeconds: Int?

        enum CodingKeys: String, CodingKey {
            case command
            case timeoutSeconds = "timeout_seconds"
        }
    }

    func call(argumentsJSON: String, context: ToolContext) async throws -> ToolOutcome {
        var args: Args
        switch WorkspaceSandbox.decode(
            Args.self,
            from: argumentsJSON,
            allowed: ["command", "timeout_seconds"],
            usage: "Expected {\"command\": string, \"timeout_seconds\": integer?}."
        ) {
        case .failure(let refusal): return .failure(refusal.text)
        case .success(let value): args = value
        }
        // `"python3 test.py"` as the whole command would ask the shell for a program of that
        // name. The result says so, so the log shows what was run.
        let unwrapped = WorkspaceSandbox.unquoted(args.command)
        let wasWrapped = unwrapped != args.command
        args.command = unwrapped
        if args.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .failure("The command must not be empty.")
        }
        if args.command.utf8.contains(0) { return .failure("The command contains an invalid character.") }
        if args.command.utf8.count > SandboxTools.maxCommandBytes {
            return .failure(
                "The command is longer than \(SandboxTools.maxCommandBytes) bytes; write a script with write_file and run that."
            )
        }
        let limits = sessions.runtime.limits
        let longest = Int(limits.maxTimeout.components.seconds)
        if let seconds = args.timeoutSeconds, !(1...longest).contains(seconds) {
            return .failure("timeout_seconds must be between 1 and \(longest).")
        }

        let opened: SandboxSessions.Opened
        switch try await SandboxTools.open(sessions, context) {
        case .failure(let refusal): return .failure(refusal.text)
        case .success(let value): opened = value
        }
        let result: SandboxResult
        do {
            result = try await opened.sandbox.run(
                SandboxCommand(
                    argv: ["/bin/sh", "-c", args.command],
                    timeout: args.timeoutSeconds.map { .seconds($0) },
                    outputCap: SandboxTools.outputBytes
                )
            )
        } catch let error as SandboxError {
            EngineTelemetry.record(
                .sandbox,
                "command_failed",
                task: context.task.id,
                fields: [
                    "command": EngineTelemetry.text(args.command),
                    "error": EngineTelemetry.text(error.localizedDescription),
                ]
            )
            return .failure(SandboxTools.withNotice(opened.started, error.localizedDescription))
        }
        // Spec §4: every command, its exit code and output (capped at 64 KiB a stream).
        EngineTelemetry.record(
            .sandbox,
            "command",
            task: context.task.id,
            fields: [
                "command": EngineTelemetry.text(args.command, limit: EngineTelemetry.contentLimit),
                "exitCode": .int(Int64(result.exitCode ?? -1)), "timedOut": .bool(result.timedOut),
                "reset": .bool(result.sandboxReset),
                "ms": .int(
                    result.duration.components.seconds * 1000 + result.duration.components.attoseconds
                        / 1_000_000_000_000_000
                ),
                "stdout": EngineTelemetry.text(result.stdout, limit: EngineTelemetry.contentLimit),
                "stderr": EngineTelemetry.text(result.stderr, limit: EngineTelemetry.contentLimit),
            ]
        )
        var text = Self.describe(result)
        if wasWrapped { text = Self.unwrappedNote + "\n" + text }
        if result.sandboxReset {
            // The runtime replaced the container: give the task its workspace copy back.
            let again = try? await sessions.reseed(taskID: context.task.id, workspace: context.workspace)
            text +=
                "\n[The sandbox had to be replaced after the timeout: everything written in it is gone."
                + (again.map { " \($0.notice)" } ?? "") + "]"
        }
        return .result(SandboxTools.withNotice(opened.started, text))
    }

    static let unwrappedNote = "[The command arrived wrapped in quotes; it was run without them.]"

    /// Exit status first, then each stream that has output. A command that failed or timed out is
    /// still a result: the model asked what happens and this is the answer.
    static func describe(_ result: SandboxResult) -> String {
        let seconds =
            Double(result.duration.components.seconds)
            + Double(result.duration.components.attoseconds) / 1e18
        var lines: [String] = []
        if result.timedOut {
            lines.append(
                "timed out after \(String(format: "%.0f", seconds)) s: the command was stopped and has no exit code"
            )
        } else {
            lines.append("exit code \(result.exitCode ?? -1)")
        }
        for (name, text, cut) in [
            ("stdout", result.stdout, result.stdoutTruncated),
            ("stderr", result.stderr, result.stderrTruncated),
        ] where !text.isEmpty || cut {
            lines.append("--- \(name) ---")
            lines.append(text.hasSuffix("\n") ? String(text.dropLast()) : text)
            if cut { lines.append("[\(name) cut at \(SandboxTools.outputBytes) bytes]") }
        }
        if result.stdout.isEmpty && result.stderr.isEmpty { lines.append("(no output)") }
        return lines.joined(separator: "\n")
    }
}

struct WriteFileTool: ToolHandler {
    let sessions: SandboxSessions

    var spec: ToolSpec { BuiltinTools.spec("write_file") }

    private struct Args: Decodable {
        var path: String
        var content: String
    }

    func call(argumentsJSON: String, context: ToolContext) async throws -> ToolOutcome {
        let args: Args
        switch WorkspaceSandbox.decode(
            Args.self,
            from: argumentsJSON,
            allowed: ["path", "content"],
            usage: "Expected {\"path\": string, \"content\": string}."
        ) {
        case .failure(let refusal): return .failure(refusal.text)
        case .success(let value): args = value
        }
        let path: SandboxPath
        do { path = try SandboxPath(WorkspaceSandbox.unquoted(args.path)) } catch {
            return .failure(error.localizedDescription)
        }
        if path.isRoot { return .failure("The path must name a file, not the workspace folder.") }
        let contents = Data(args.content.utf8)
        if contents.contains(0) { return .failure("The content contains an invalid character.") }
        if contents.count > SandboxTools.maxWriteBytes {
            return .failure(
                "The content is larger than \(SandboxTools.maxWriteBytes) bytes; write the file in parts with run_command."
            )
        }

        let opened: SandboxSessions.Opened
        switch try await SandboxTools.open(sessions, context) {
        case .failure(let refusal): return .failure(refusal.text)
        case .success(let value): opened = value
        }
        do {
            try await opened.sandbox.writeFile(path, contents: contents)
        } catch let error as SandboxError {
            return .failure(SandboxTools.withNotice(opened.started, error.localizedDescription))
        }
        return .result(
            SandboxTools.withNotice(
                opened.started,
                "Wrote \(contents.count) bytes to \(path) in the sandbox."
            )
        )
    }
}
