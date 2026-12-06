import Foundation
import MinionsCore
import MinionsEngine
import Testing

private struct EchoTool: ToolHandler {
    var spec: ToolSpec
    func call(argumentsJSON: String, context: ToolContext) async throws -> ToolOutcome {
        .result("ran \(spec.name)")
    }
}

private func tool(_ name: String, requires: Capability?) -> EchoTool {
    EchoTool(spec: ToolSpec(name: name, description: name, parametersJSONSchema: "{}", requires: requires))
}

private func context(grants: Set<Capability>, allowed: Set<Capability>) -> ToolContext {
    let agent = AgentProfile(name: "a", instructions: "", allowedCapabilities: allowed)
    let now = Date()
    let task = TaskRecord(
        id: UUID(),
        agentID: agent.id,
        request: "r",
        grants: grants,
        createdAt: now,
        updatedAt: now
    )
    return ToolContext(task: task, agent: agent)
}

@Suite struct ToolRegistryTests {
    let registry = ToolRegistry([
        tool("read_file", requires: .workspaceRead),
        tool("web_fetch", requires: .webFetch),
        tool("ask_user", requires: nil),
    ])

    @Test func offersOnlyGrantedTools() {
        let ctx = context(grants: [.workspaceRead], allowed: [.workspaceRead, .webFetch])
        #expect(registry.specs(for: ctx).map(\.name) == ["read_file", "ask_user"])
    }

    @Test func taskGrantBeyondAgentAllowanceGainsNothing() async throws {
        let ctx = context(grants: [.webFetch], allowed: [])
        #expect(registry.specs(for: ctx).map(\.name) == ["ask_user"])
        let call = ToolCall(id: "1", name: "web_fetch", argumentsJSON: "{}")
        guard case .failure(let refusal) = registry.authorise(call, context: ctx) else {
            Issue.record("expected a refusal")
            return
        }
        #expect(refusal == .notGranted(tool: "web_fetch", capability: .webFetch))
        #expect(try await registry.run(call, context: ctx) == .failure(refusal.messageForModel))
    }

    @Test func runsGrantedTool() async throws {
        let ctx = context(grants: [.webFetch], allowed: [.webFetch])
        let call = ToolCall(id: "1", name: "web_fetch", argumentsJSON: #"{"url":"https://example.com"}"#)
        #expect(try await registry.run(call, context: ctx) == .result("ran web_fetch"))
    }

    @Test func refusesUnknownToolAndBadArguments() {
        let ctx = context(grants: [], allowed: [])
        func refusal(_ call: ToolCall) -> ToolRefusal? {
            if case .failure(let r) = registry.authorise(call, context: ctx) { return r }
            return nil
        }
        #expect(refusal(ToolCall(id: "1", name: "rm", argumentsJSON: "{}")) == .unknownTool("rm"))
        #expect(
            refusal(ToolCall(id: "2", name: "ask_user", argumentsJSON: "[1]"))
                == .argumentsNotJSONObject(tool: "ask_user")
        )
        let big = #"{"q":""# + String(repeating: "x", count: ToolRegistry.maxArgumentBytes) + #""}"#
        #expect(
            refusal(ToolCall(id: "3", name: "ask_user", argumentsJSON: big))
                == .argumentsTooLarge(tool: "ask_user", limit: ToolRegistry.maxArgumentBytes)
        )
    }

    @Test func laterRegistrationReplacesInPlace() {
        var r = registry
        r.register(tool("read_file", requires: nil))
        #expect(r.names == ["read_file", "web_fetch", "ask_user"])
        #expect(r.specs(for: context(grants: [], allowed: [])).map(\.name) == ["read_file", "ask_user"])
    }
}

/// D-129 (user 5 Dec: "please add the optional per agent grant as suggested"): an agent can have
/// tools switched off. That only narrows what its grants give; tools that need no grant stay.
@Suite struct AgentToolSwitchTests {
    let registry = ToolRegistry([
        tool("read_file", requires: .workspaceRead),
        tool("search_files", requires: .workspaceRead),
        tool("ask_user", requires: nil),
    ])

    func context(off: Set<String>) -> ToolContext {
        var ctx = switchContext(grants: [.workspaceRead], allowed: [.workspaceRead])
        ctx.agent.disabledTools = off
        return ctx
    }

    @Test func aSwitchedOffToolIsNeitherOfferedNorRun() async throws {
        let ctx = context(off: ["read_file"])
        #expect(registry.specs(for: ctx).map(\.name) == ["search_files", "ask_user"])
        let call = ToolCall(id: "1", name: "read_file", argumentsJSON: "{}")
        guard case .failure(let refusal) = registry.authorise(call, context: ctx) else {
            Issue.record("expected a refusal")
            return
        }
        #expect(refusal == .switchedOff(tool: "read_file"))
        #expect(try await registry.run(call, context: ctx) == .failure(refusal.messageForModel))
    }

    @Test func toolsThatNeedNoGrantCannotBeSwitchedOff() {
        #expect(
            registry.specs(for: context(off: ["ask_user"])).map(\.name) == [
                "read_file", "search_files", "ask_user",
            ]
        )
    }

    @Test func switchingOffNeverAddsAnything() {
        var ctx = context(off: ["web_fetch"])
        ctx.agent.allowedCapabilities = []
        #expect(registry.specs(for: ctx).map(\.name) == ["ask_user"])
    }
}

func switchContext(grants: Set<Capability>, allowed: Set<Capability>) -> ToolContext {
    let agent = AgentProfile(name: "a", instructions: "", allowedCapabilities: allowed)
    let now = Date()
    let task = TaskRecord(
        id: UUID(),
        agentID: agent.id,
        request: "r",
        grants: grants,
        createdAt: now,
        updatedAt: now
    )
    return ToolContext(task: task, agent: agent)
}
