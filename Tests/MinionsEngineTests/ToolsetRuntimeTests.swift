import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Testing

// toolsets (D-043): an agent's published toolset — its image for the sandbox, its tools through MCP.
private let manifest = """
    {"name": "csv-kit", "version": "1.0.0", "description": "CSV helpers.",
     "tools": [{"name": "count_rows", "description": "Counts rows.",
                "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}},
                "command": ["python3", "count_rows.py"]}]}
    """

private let image = SandboxImage(
    reference: "mlx-minions-toolset-csv-kit:1.0.0",
    digest: "sha256:" + String(repeating: "b", count: 64)
)

private struct ToolsetRig {
    let stores: EngineStores
    let runtime: StubSandboxRuntime
    let sessions: SandboxSessions
    let agent: AgentProfile

    static func make(publish: Bool) async throws -> ToolsetRig {
        let stores = try MinionsStores.inMemory()
        let agent = AgentProfile(
            name: "Analyst",
            instructions: "x",
            allowedCapabilities: [.sandbox],
            toolset: "csv-kit"
        )
        try await stores.agents.saveAgent(agent)
        if publish {
            let record = try await stores.toolsets.propose(
                ToolsetDraft(
                    manifest: try ToolsetManifest.decode(Data(manifest.utf8)),
                    files: ["toolset.json": manifest],
                    note: "",
                    taskID: UUID(),
                    agentID: agent.id
                )
            )
            try await stores.toolsets.markBuilding(id: record.id)
            try await stores.toolsets.markBuilt(
                id: record.id,
                image: image.reference,
                digest: image.digest,
                scan: ToolsetScan(findings: 0, summary: "0")
            )
            try await stores.toolsets.markPublished(id: record.id)
        }
        // The stub answers the MCP call the way the image's server would.
        let runtime = StubSandboxRuntime { command in
            guard command.argv.joined(separator: " ").contains(ToolsetMCPServer.path) else {
                return StubCommandOutcome(stdout: "")
            }
            return StubCommandOutcome(
                stdout: #"{"jsonrpc": "2.0", "id": 1, "result": {}}"# + "\n"
                    + #"{"jsonrpc": "2.0", "id": 2, "result": {"content": [{"type": "text", "text": "3"}], "isError": false}}"#
                    + "\n"
            )
        }
        return ToolsetRig(
            stores: stores,
            runtime: runtime,
            sessions: SandboxSessions(runtime: runtime),
            agent: agent
        )
    }

    func loop(_ model: LoopScriptModel) -> AgentLoop {
        var registry = ToolRegistry(SandboxTools.all(sessions: sessions))
        registry.register(provider: ToolsetCallProvider(sessions: sessions))
        return AgentLoop(stores: stores, model: model, tools: registry, sandboxes: sessions)
    }

    func task(_ grants: Set<Capability>) async throws -> TaskRecord {
        try await stores.lifecycle.create(
            NewTask(agentID: agent.id, request: "count", grants: grants),
            by: .user
        )
    }
}

@Suite struct ToolsetRuntimeTests {
    @Test func anUnpublishedToolsetFailsTheTaskInsteadOfRunningWithoutIt() async throws {
        let rig = try await ToolsetRig.make(publish: false)
        let task = try await rig.task([.sandbox])
        let model = LoopScriptModel([answerTurn("never")])
        let done = try await rig.loop(model).run(taskID: task.id)
        #expect(done.state == .failed)
        #expect(done.failureReason == "the agent's toolset csv-kit isn't published (Toolsets page)")
        #expect(model.requests.isEmpty)
    }

    @Test func aPublishedToolsetsToolsAreOfferedAndCalledInItsImage() async throws {
        let rig = try await ToolsetRig.make(publish: true)
        let task = try await rig.task([.sandbox])
        let model = LoopScriptModel([
            callTurn("csv_kit__count_rows", args: #"{"text": "a\nb\nc"}"#),
            answerTurn("3 rows"),
        ])
        let done = try await rig.loop(model).run(taskID: task.id)
        #expect(done.state == .completed)
        #expect(model.requests.first?.tools.map(\.name).contains("csv_kit__count_rows") == true)
        #expect(model.requests.last?.messages.last?.content.hasSuffix("3") == true)
        #expect(await rig.runtime.images[task.id] == image)
    }

    @Test func withoutTheSandboxGrantTheToolsArentOffered() async throws {
        let rig = try await ToolsetRig.make(publish: true)
        let task = try await rig.task([])
        let model = LoopScriptModel([answerTurn("ok")])
        _ = try await rig.loop(model).run(taskID: task.id)
        #expect(model.requests.first?.tools.map(\.name).contains("csv_kit__count_rows") == false)
    }

    @Test func theAgentsToolsetIsStored() async throws {
        let rig = try await ToolsetRig.make(publish: false)
        #expect(try await rig.stores.agents.agent(id: rig.agent.id)?.toolset == "csv-kit")
        var bad = rig.agent
        bad.toolset = "Bad Name"
        await #expect(throws: TaskStoreError.self) { try await rig.stores.agents.saveAgent(bad) }
    }
}
