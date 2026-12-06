import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Synchronization
import Testing

// xcode-acp step 2 (D-109): proposals are staged in the task's workspace copy and never written
// to the folder; an editor over ACP writes a file only after the user allows it, and never over
// a file that changed since the agent read it.
@Suite struct EditToolsTests {
    private func folder(_ files: [String: String]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("edits-\(UUID().uuidString)")
        for (path, text) in files {
            let file = url.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try text.write(to: file, atomically: true, encoding: .utf8)
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func context(_ stores: EngineStores, workspace: URL?) async throws -> ToolContext {
        let agent = AgentProfile(
            name: "Swift Engineer",
            instructions: "x",
            allowedCapabilities: [.proposeEdits]
        )
        try await stores.agents.saveAgent(agent)
        let task = try await stores.tasks.createTask(
            NewTask(agentID: agent.id, request: "change it", grants: [.proposeEdits], workspace: workspace)
        )
        return ToolContext(task: task, agent: agent, workspace: workspace)
    }

    private func call(_ name: String, _ args: String, _ ctx: ToolContext, _ stores: EngineStores) async throws
        -> ToolOutcome
    {
        let tool = EditTools.all(stores: stores).first { $0.spec.name == name }!
        return try await tool.call(argumentsJSON: args, context: ctx)
    }

    @Test func proposalsAreStagedNeverWritten() async throws {
        let stores = try MinionsStores.inMemory()
        let root = try folder(["App.swift": "let title = \"Hi\"\nprint(title)\n"])
        let ctx = try await context(stores, workspace: root)
        let edit = try await call(
            "propose_edit",
            #"{"path":"App.swift","old_text":"\"Hi\"","new_text":"\"Hello\""}"#,
            ctx,
            stores
        )
        guard case .result(let text) = edit else {
            Issue.record("\(edit)")
            return
        }
        #expect(text.contains("Not written yet") && text.contains("read_file still shows"))
        _ = try await call(
            "propose_write",
            #"{"path":"./Views/Main.swift","content":"struct Main {}\n"}"#,
            ctx,
            stores
        )
        // The folder is untouched; the copy holds both changes for review.
        #expect(
            try String(contentsOf: root.appendingPathComponent("App.swift"), encoding: .utf8).contains(
                "\"Hi\""
            )
        )
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Views/Main.swift").path))
        let review = try #require(try await stores.workspaceCopies.copy(taskID: ctx.task.id)).review
        #expect(review.files.map(\.path) == ["App.swift", "Views/Main.swift"])
        #expect(review.files[0].after?.contains("\"Hello\"") == true && review.files[1].before == nil)
    }

    @Test func editsMustMatchOnceAndPathsStayInside() async throws {
        let stores = try MinionsStores.inMemory()
        let root = try folder(["A.swift": "x\nx\n"])
        let ctx = try await context(stores, workspace: root)
        for (args, says) in [
            (#"{"path":"A.swift","old_text":"x","new_text":"y"}"#, "appears 2 times"),
            (#"{"path":"A.swift","old_text":"z","new_text":"y"}"#, "was not found"),
            (#"{"path":"B.swift","old_text":"x","new_text":"y"}"#, "use propose_write"),
            (#"{"path":"../escape.swift","old_text":"x","new_text":"y"}"#, "inside the workspace"),
            (#"{"path":".git/config","old_text":"x","new_text":"y"}"#, "inside the workspace"),
        ] {
            let outcome = try await call("propose_edit", args, ctx, stores)
            guard case .failure(let text) = outcome else {
                Issue.record("\(args) → \(outcome)")
                continue
            }
            #expect(text.contains(says), "\(args) → \(text)")
        }
        let none = try await context(stores, workspace: nil)
        let outcome = try await call("propose_write", #"{"path":"a.txt","content":"x"}"#, none, stores)
        guard case .failure(let text) = outcome else {
            Issue.record("no workspace")
            return
        }
        #expect(text.contains("no workspace"))
        #expect(EditTools.all(stores: stores).allSatisfy { $0.spec.requires == .proposeEdits })
    }
}

// A model that proposes one change, then answers; and an editor that allows, reads and writes.
private struct ScriptBackend: EngineBackend {
    let model: any ChatModel
    var name: String { "script" }
    var sandbox: any SandboxRuntime { StubSandboxRuntime() }
    var web: any WebFetching { StubWeb() }
}

@Suite struct ACPEditTests {
    private final class Editor: Sendable {
        let sent = Mutex<[JSONValue]>([])
        let files = Mutex<[String: String]>([:])
        let decision: String
        let agent = Mutex<ACPAgent?>(nil)
        init(decision: String, files: [String: String]) {
            self.decision = decision
            self.files.withLock { $0 = files }
        }

        /// Answers the agent's requests the way an editor would.
        func receive(_ line: String) {
            guard let message = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)) else {
                return
            }
            sent.withLock { $0.append(message) }
            guard let method = message["method"]?.string, let id = message["id"] else { return }
            let params = message["params"] ?? [:]
            let result: JSONValue
            switch method {
            case "session/request_permission":
                result = ["outcome": ["outcome": "selected", "optionId": .string(decision)]]
            case "fs/read_text_file":
                let path = params["path"]?.string ?? ""
                result = ["content": .string(files.withLock { $0[path] } ?? "")]
            case "fs/write_text_file":
                files.withLock { $0[params["path"]?.string ?? ""] = params["content"]?.string ?? "" }
                result = [:]
            default:
                result = [:]
            }
            let reply = JSONValue.object(["jsonrpc": "2.0", "id": id, "result": result]).line()
            let agent = self.agent.withLock { $0 }
            Task { await agent?.handle(line: reply) }
        }

        func updates() -> [JSONValue] {
            sent.withLock { $0 }.filter { $0["method"]?.string == "session/update" }.compactMap {
                $0["params"]?["update"]
            }
        }
    }

    private func run(decision: String, editorText: String? = nil) async throws -> (Editor, URL, EngineStores)
    {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "acp-edit-\(UUID().uuidString)"
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let original = "Text(\"Hi\")\n"
        try original.write(to: root.appendingPathComponent("View.swift"), atomically: true, encoding: .utf8)
        let path = root.appendingPathComponent("View.swift").standardizedFileURL.path
        let stores = try MinionsStores.inMemory()
        try await stores.agents.saveAgent(
            AgentProfile(
                name: "Xcode Lead",
                instructions: "x",
                allowedCapabilities: [.workspaceRead, .proposeEdits]
            )
        )
        let model = LoopScriptModel([
            callTurn("propose_edit", args: #"{"path":"View.swift","old_text":"Hi","new_text":"Hello"}"#),
            answerTurn("Changed the greeting."),
        ])
        let engine = MinionsEngine(backend: ScriptBackend(model: model), stores: stores)
        let queue = engine.makeTaskQueue()
        await queue.start()
        let editor = Editor(decision: decision, files: [path: editorText ?? original])
        let agent = ACPAgent(
            configuration: .init(
                agentName: "Xcode Lead",
                grants: [.workspaceRead, .proposeEdits],
                pollInterval: .milliseconds(20)
            ),
            stores: stores,
            queue: queue,
            send: { editor.receive($0) }
        )
        editor.agent.withLock { $0 = agent }
        for message: JSONValue in [
            [
                "jsonrpc": "2.0", "id": 0, "method": "initialize",
                "params": [
                    "protocolVersion": 1,
                    "clientCapabilities": ["fs": ["readTextFile": true, "writeTextFile": true]],
                ],
            ],
            [
                "jsonrpc": "2.0", "id": 1, "method": "session/new",
                "params": ["cwd": .string(root.path), "mcpServers": []],
            ],
        ] {
            await agent.handle(line: message.line())
        }
        let session = try #require(
            editor.sent.withLock { $0 }.first { $0["id"]?.number == 1 }?["result"]?["sessionId"]?.string
        )
        await agent.handle(
            line: JSONValue.object([
                "jsonrpc": "2.0", "id": 2, "method": "session/prompt",
                "params": [
                    "sessionId": .string(session), "prompt": [["type": "text", "text": "Say hello"]],
                ],
            ]).line()
        )
        await agent.drain()
        await queue.stop()
        return (editor, root, stores)
    }

    private func path(_ root: URL) -> String {
        root.appendingPathComponent("View.swift").standardizedFileURL.path
    }

    @Test func anAllowedEditIsWrittenByTheEditorAndRecorded() async throws {
        let (editor, root, stores) = try await run(decision: "apply")
        #expect(editor.files.withLock { $0[path(root)] } == "Text(\"Hello\")\n")
        // MLX-Minions itself never wrote the folder: the editor did.
        #expect(
            try String(contentsOf: root.appendingPathComponent("View.swift"), encoding: .utf8)
                == "Text(\"Hi\")\n"
        )
        let edit = try #require(editor.updates().first { $0["kind"]?.string == "edit" })
        #expect(edit["content"]?.array?.first?["type"]?.string == "diff")
        #expect(edit["content"]?.array?.first?["newText"]?.string == "Text(\"Hello\")\n")
        #expect(
            editor.updates().contains {
                $0["status"]?.string == "completed" && $0["toolCallId"] == edit["toolCallId"]
            }
        )
        let applied = try await stores.audit.entries(
            matching: AuditFilter(action: .changesApplied),
            before: nil,
            limit: 10
        )
        #expect(applied.count == 1)
        #expect(editor.sent.withLock { $0 }.contains { $0["result"]?["stopReason"]?.string == "end_turn" })
    }

    @Test func aSkippedEditIsNotWritten() async throws {
        let (editor, root, _) = try await run(decision: "skip")
        #expect(editor.files.withLock { $0[path(root)] } == "Text(\"Hi\")\n")
        #expect(!editor.sent.withLock { $0 }.contains { $0["method"]?.string == "fs/write_text_file" })
    }

    @Test func aFileTheUserChangedMeanwhileIsKept() async throws {
        let (editor, root, _) = try await run(decision: "apply", editorText: "Text(\"Mine\")\n")
        #expect(editor.files.withLock { $0[path(root)] } == "Text(\"Mine\")\n")
        #expect(!editor.sent.withLock { $0 }.contains { $0["method"]?.string == "fs/write_text_file" })
    }
}
