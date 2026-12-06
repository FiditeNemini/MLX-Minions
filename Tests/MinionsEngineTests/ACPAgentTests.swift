import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Synchronization
import Testing

// xcode-acp (D-108): MLX-Minions as an ACP agent over stdio. One JSON-RPC message per line; a
// session is a task with the editor's folder as its read-only workspace; steps stream back.
@Suite struct ACPAgentTests {
    private final class Outbox: Sendable {
        private let lines = Mutex<[String]>([])
        func append(_ line: String) { lines.withLock { $0.append(line) } }
        var messages: [JSONValue] {
            lines.withLock { $0 }.compactMap {
                try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))
            }
        }
        var raw: [String] { lines.withLock { $0 } }
    }

    private struct Rig {
        let stores: EngineStores
        let queue: TaskQueue
        let agent: ACPAgent
        let outbox: Outbox
        let folder: URL

        static func make() async throws -> Rig {
            let stores = try MinionsStores.inMemory()
            try await stores.agents.saveAgent(
                AgentProfile(
                    name: "Xcode Lead",
                    instructions: "Help with Swift.",
                    allowedCapabilities: [.workspaceRead]
                )
            )
            let engine = MinionsEngine(backend: StubBackend(), stores: stores)
            let queue = engine.makeTaskQueue()
            await queue.start()
            let outbox = Outbox()
            let agent = ACPAgent(
                configuration: .init(agentName: "Xcode Lead", pollInterval: .milliseconds(20)),
                stores: stores,
                queue: queue,
                send: { outbox.append($0) }
            )
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
                "acp-\(UUID().uuidString)"
            )
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return Rig(stores: stores, queue: queue, agent: agent, outbox: outbox, folder: folder)
        }

        func send(_ message: JSONValue) async { await agent.handle(line: message.line()) }

        func result(_ id: Int) -> JSONValue? {
            outbox.messages.first { $0["id"]?.number == Double(id) }?["result"]
        }

        func updates() -> [JSONValue] {
            outbox.messages.filter { $0["method"]?.string == "session/update" }.compactMap {
                $0["params"]?["update"]
            }
        }
    }

    @Test func initializeNewSessionAndAPromptStreamTheAnswer() async throws {
        let rig = try await Rig.make()
        await rig.send(["jsonrpc": "2.0", "id": 0, "method": "initialize", "params": ["protocolVersion": 1]])
        let initialised = try #require(rig.result(0))
        #expect(initialised["protocolVersion"]?.number == 1)
        #expect(initialised["agentInfo"]?["name"]?.string == "mlx-minions")
        #expect(initialised["agentCapabilities"]?["loadSession"] == .bool(false))

        await rig.send([
            "jsonrpc": "2.0", "id": 1, "method": "session/new",
            "params": ["cwd": .string(rig.folder.path), "mcpServers": []],
        ])
        let session = try #require(rig.result(1)?["sessionId"]?.string)
        #expect(session.hasPrefix("sess_"))

        await rig.send([
            "jsonrpc": "2.0", "id": 2, "method": "session/prompt",
            "params": [
                "sessionId": .string(session),
                "prompt": [["type": "text", "text": "What does main.swift do?"]],
            ],
        ])
        await rig.agent.drain()
        #expect(rig.result(2)?["stopReason"]?.string == "end_turn")
        let chunks = rig.updates().filter { $0["sessionUpdate"]?.string == "agent_message_chunk" }
        #expect(chunks.first?["content"]?["text"]?.string?.contains("What does main.swift do?") == true)
        // Every line is one JSON message with no raw newline (ACP framing).
        #expect(rig.outbox.raw.allSatisfy { !$0.contains("\n") })

        // The session's task reads the editor's folder and is filed under the Xcode project.
        let task = try #require(try await rig.stores.tasks.tasks(state: nil, agentID: nil).first)
        #expect(task.workspace?.standardizedFileURL.path == rig.folder.standardizedFileURL.path)
        #expect(task.grants == [.workspaceRead] && task.project == "Xcode")

        // A second prompt continues the same conversation as a follow-up task.
        await rig.send([
            "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
            "params": [
                "sessionId": .string(session), "prompt": [["type": "text", "text": "And the tests?"]],
            ],
        ])
        await rig.agent.drain()
        #expect(rig.result(3)?["stopReason"]?.string == "end_turn")
        let tasks = try await rig.stores.tasks.tasks(state: nil, agentID: nil)
        #expect(tasks.count == 2 && tasks.contains { $0.continuesTaskID == task.id })
        await rig.queue.stop()
    }

    @Test func badMessagesGetJSONRPCErrors() async throws {
        let rig = try await Rig.make()
        await rig.agent.handle(line: "{not json")
        await rig.send(["jsonrpc": "2.0", "id": 5, "method": "session/load", "params": [:]])
        await rig.send([
            "jsonrpc": "2.0", "id": 6, "method": "session/new", "params": ["cwd": "relative/path"],
        ])
        await rig.send([
            "jsonrpc": "2.0", "id": 7, "method": "session/prompt",
            "params": ["sessionId": "sess_nope", "prompt": [["type": "text", "text": "hi"]]],
        ])
        let codes = rig.outbox.messages.compactMap { $0["error"]?["code"]?.number }
        #expect(codes == [-32700, -32601, -32602, -32602])
        // An unknown notification (no id) is ignored, not answered.
        await rig.send(["jsonrpc": "2.0", "method": "$/something", "params": [:]])
        #expect(rig.outbox.messages.count == 4)
        await rig.queue.stop()
    }

    @Test func stepsMapToThoughtsMessagesAndToolCalls() {
        let task = UUID()
        func step(_ n: Int, _ kind: TaskStepKind, _ content: String, tool: String? = nil, call: String? = nil)
            -> TaskStep
        {
            TaskStep(
                taskID: task,
                sequence: n,
                kind: kind,
                content: content,
                toolName: tool,
                toolCallID: call,
                createdAt: Date()
            )
        }
        let cwd = URL(fileURLWithPath: "/tmp/project")
        let steps = [
            step(1, .note, "Let me look at the file."),
            step(2, .modelTurn, ""),
            step(3, .toolCall, #"{"path":"Sources/App.swift"}"#, tool: "read_file", call: "c1"),
            step(4, .toolResult, String(repeating: "x", count: 5000), tool: "read_file", call: "c1"),
            step(5, .modelTurn, "It defines the app."),
            step(6, .note, "trailing"),
        ]
        let running = ACPUpdates.updates(for: steps, from: 0, finished: false, cwd: cwd)
        #expect(running.next == 5)  // the trailing note waits to see what follows it
        let kinds = running.updates.compactMap { $0["sessionUpdate"]?.string }
        #expect(kinds == ["agent_thought_chunk", "tool_call", "tool_call_update", "agent_message_chunk"])
        let call = running.updates[1]
        #expect(call["kind"]?.string == "read" && call["toolCallId"]?.string == "c1")
        #expect(call["title"]?.string == "read_file: Sources/App.swift")
        #expect(call["locations"]?.array?.first?["path"]?.string == "/tmp/project/Sources/App.swift")
        let result = running.updates[2]["content"]?.array?.first?["content"]?["text"]?.string ?? ""
        #expect(result.count < 4100 && result.contains("cut"))
        #expect(ACPUpdates.kind("run_command") == "execute" && ACPUpdates.kind("web_fetch") == "fetch")
        // Once the task has finished, a trailing note that wasn't reasoning is dropped.
        let done = ACPUpdates.updates(for: steps, from: running.next, finished: true, cwd: cwd)
        #expect(done.next == 6 && done.updates.isEmpty)
    }

    @Test func promptTextNamesLinkedAndEmbeddedFiles() {
        let text = ACPAgent.promptTextForTesting([
            ["type": "text", "text": "Fix this."],
            ["type": "resource_link", "uri": "file:///p/A.swift", "name": "A.swift"],
            ["type": "resource", "resource": ["uri": "file:///p/B.swift", "text": "let b = 1"]],
            ["type": "image", "data": "AAAA", "mimeType": "image/png"],
        ])
        #expect(text.contains("Fix this."))
        #expect(text.contains("[Attached file: A.swift (file:///p/A.swift)]"))
        #expect(text.contains("let b = 1"))
        #expect(!text.contains("AAAA"))
    }

    @Test func stopReasonsFollowTheTaskOutcome() {
        var task = TaskRecord(
            id: UUID(),
            agentID: UUID(),
            request: "x",
            grants: [],
            createdAt: Date(),
            updatedAt: Date()
        )
        task.state = .completed
        #expect(ACPUpdates.stopReason(task, cancelled: false) == "end_turn")
        #expect(ACPUpdates.stopReason(task, cancelled: true) == "cancelled")
        task.state = .failed
        task.failureReason = "budget: token limit reached"
        #expect(ACPUpdates.stopReason(task, cancelled: false) == "max_tokens")
        task.failureReason = "budget: step limit reached"
        #expect(ACPUpdates.stopReason(task, cancelled: false) == "max_turn_requests")
    }
}
