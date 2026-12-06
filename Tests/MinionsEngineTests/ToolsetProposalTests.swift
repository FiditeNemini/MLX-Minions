import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Testing

// toolsets (D-043): the Toolsmith proposes; nothing is built until the user approves.
private struct Bench {
    let stores: EngineStores
    let sessions: SandboxSessions
    let context: ToolContext

    static func make() async throws -> Bench {
        let stores = try MinionsStores.inMemory()
        let agent = AgentProfile(name: "Toolsmith", instructions: "x", allowedCapabilities: [.sandbox])
        try await stores.agents.saveAgent(agent)
        var task = try await stores.lifecycle.create(
            NewTask(agentID: agent.id, request: "make tools", grants: [.sandbox]),
            by: .user
        )
        task = try await stores.lifecycle.move(taskID: task.id, to: .running, by: .system)
        let sessions = SandboxSessions(runtime: StubSandboxRuntime { _ in StubCommandOutcome(stdout: "") })
        return Bench(stores: stores, sessions: sessions, context: ToolContext(task: task, agent: agent))
    }

    func write(_ files: [String: String]) async throws {
        let sandbox = try await sessions.open(taskID: context.task.id, workspace: nil).sandbox
        for (path, text) in files {
            try await sandbox.writeFile(try SandboxPath(path), contents: Data(text.utf8))
        }
    }

    func propose(_ args: String = "{}") async throws -> ToolOutcome {
        let tool = ToolsetTools.all(sessions: sessions, stores: stores).first {
            $0.spec.name == "propose_toolset"
        }!
        return try await tool.call(argumentsJSON: args, context: context)
    }
}

private let manifest = """
    {"name": "csv-kit", "version": "1.0.0", "description": "Small CSV helpers.",
     "tools": [{"name": "count_rows", "description": "Counts rows.", "inputSchema": {"type": "object"},
                "command": ["python3", "count_rows.py"]}]}
    """

@Suite struct ToolsetProposalTests {
    @Test func aProposalStoresTheManifestAndFilesAndBuildsNothing() async throws {
        let bench = try await Bench.make()
        try await bench.write([
            "toolset/toolset.json": manifest,
            "toolset/count_rows.py": "import sys, json\nprint(len(sys.stdin.read().splitlines()))\n",
            "notes.txt": "not part of the toolset",
        ])
        let outcome = try await bench.propose(#"{"note": "for the CSV tasks"}"#)
        guard case .result(let text) = outcome else {
            Issue.record("\(outcome)")
            return
        }
        #expect(text.contains("csv-kit 1.0.0"))
        #expect(text.contains("the user"))
        let all = try await bench.stores.toolsets.all()
        let record = try #require(all.first)
        #expect(record.state == .proposed)
        #expect(record.name == "csv-kit" && record.version == "1.0.0")
        #expect(record.files.keys.sorted() == ["count_rows.py", "toolset.json"])
        #expect(record.note == "for the CSV tasks")
        #expect(record.taskID == bench.context.task.id)
        let audit = try await bench.stores.audit.entries(
            matching: AuditFilter(action: .toolsetProposed),
            before: nil,
            limit: 5
        )
        #expect(audit.count == 1)
    }

    @Test func aBadManifestIsSentBackWithTheReason() async throws {
        let bench = try await Bench.make()
        try await bench.write(["toolset/toolset.json": #"{"name": "Bad Name"}"#])
        guard case .failure(let text) = try await bench.propose() else {
            Issue.record("accepted")
            return
        }
        #expect(text.contains("toolset.json"))
        #expect(try await bench.stores.toolsets.all().isEmpty)
    }

    @Test func aMissingManifestIsExplained() async throws {
        let bench = try await Bench.make()
        try await bench.write(["toolset/tool.py": "print(1)"])
        guard case .failure(let text) = try await bench.propose() else {
            Issue.record("accepted")
            return
        }
        #expect(text.contains("toolset/toolset.json"))
    }

    @Test func theToolNeedsTheSandboxGrant() {
        let spec = BuiltinTools.spec("propose_toolset")
        #expect(spec.requires == .sandbox)
    }

    @Test func statesMoveOnlyForward() async throws {
        let bench = try await Bench.make()
        try await bench.write(["toolset/toolset.json": manifest])
        _ = try await bench.propose()
        let store = bench.stores.toolsets
        let id = try #require(try await store.all().first).id
        await #expect(throws: ToolsetError.self) { try await store.markPublished(id: id) }  // not built
        try await store.markBuilding(id: id)
        try await store.markBuilt(
            id: id,
            image: "mlx-minions-toolset-csv-kit:1.0.0",
            digest: "sha256:" + String(repeating: "a", count: 64),
            scan: ToolsetScan(findings: 0, summary: "0 vulnerabilities")
        )
        let published = try await store.markPublished(id: id)
        #expect(published.state == .published)
        #expect(try await store.published(name: "csv-kit")?.id == id)
        await #expect(throws: ToolsetError.self) { try await store.reject(id: id) }  // published stays
    }
}
