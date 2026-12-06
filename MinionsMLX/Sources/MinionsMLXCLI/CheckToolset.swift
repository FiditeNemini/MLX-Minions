import ArgumentParser
import Foundation
import MinionsContainer
import MinionsEngine

/// toolsets (D-043): builds a small sample toolset the way Approve Build does (pinned base,
/// toolset files, MCP server; Trivy scan), then runs it as a task sandbox would — offline, by
/// digest — and calls a tool through the image's MCP server. Removes its container; the sample
/// image `mlx-minions-toolset-sample-kit:1.0.0` stays (delete it with `container image rm`).
struct CheckToolset: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "check-toolset",
        abstract: "Build a sample toolset image, scan it, and call a tool through its MCP server."
    )

    func run() async throws {
        let files = [
            "toolset.json": #"""
            {"name": "sample-kit", "version": "1.0.0", "description": "A sample toolset for the self-check.",
             "tools": [{"name": "word_count", "description": "Counts the words of a text.",
                        "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}, "required": ["text"]},
                        "command": ["python3", "word_count.py"]}]}
            """#,
            "word_count.py": "import json, sys\nprint(len(json.load(sys.stdin)['text'].split()))\n",
        ]
        guard let manifest = try? ToolsetManifest.decode(Data(files["toolset.json"]!.utf8)) else {
            throw ValidationError("the sample manifest doesn't read")
        }
        let record = ToolsetRecord(
            id: UUID(),
            name: manifest.name,
            version: manifest.version,
            files: files,
            note: "",
            taskID: UUID(),
            agentID: UUID(),
            state: .building,
            createdAt: Date(),
            updatedAt: Date()
        )
        var failed = false
        func report(_ ok: Bool, _ name: String, _ detail: String = "") {
            print("\(ok ? "ok  " : "FAIL") \(name)\(detail.isEmpty ? "" : " — \(detail)")")
            if !ok { failed = true }
        }

        FileHandle.standardError.write(
            Data("building the sample toolset (first build may take a few minutes)…\n".utf8)
        )
        let built: ToolsetBuilder.Built
        do { built = try await ToolsetBuilder().build(record) } catch {
            report(false, "build", error.localizedDescription)
            throw ExitCode.failure
        }
        report(
            built.digest.hasPrefix("sha256:"),
            "built by digest",
            "\(built.image) \(built.digest.prefix(19))…"
        )
        report(built.scan.findings == 0, "Trivy scan", built.scan.summary)

        let sandbox = AppleContainerSandbox(
            configuration: AppleContainerConfiguration(image: built.image, imageDigest: built.digest)
        )
        let task = try await sandbox.create(taskID: UUID())
        defer { Task { try? await task.destroy() } }
        let request = ToolsetMCPServer.callRequest(
            tool: "sample_kit__word_count",
            argumentsJSON: #"{"text": "one two three four"}"#
        )
        let result = try await task.run(
            SandboxCommand(
                argv: [
                    "/bin/sh", "-c", "printf %s \"$1\" | python3 \(ToolsetMCPServer.path)", "sh", request,
                ],
                timeout: .seconds(60)
            )
        )
        let call = ToolsetMCPServer.parseCall(result.stdout)
        report(
            !call.isError && call.text.trimmingCharacters(in: .whitespacesAndNewlines) == "4",
            "MCP tools/call in the sandbox",
            call.text.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        let offline = try await task.run(
            SandboxCommand(
                argv: [
                    "/bin/sh", "-c",
                    "python3 -c \"import urllib.request; urllib.request.urlopen('http://1.1.1.1', timeout=5)\"",
                ],
                timeout: .seconds(30)
            )
        )
        report(
            offline.exitCode != 0,
            "still offline",
            "network call exit \(offline.exitCode.map(String.init) ?? "none")"
        )
        try? await task.destroy()
        if failed { throw ExitCode.failure }
    }
}
