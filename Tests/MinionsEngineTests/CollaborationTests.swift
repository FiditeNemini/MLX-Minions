import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Synchronization
import Testing

// RT-014..016: artifact tools, messages between agents, one-level delegation.

/// Answers from the request alone, so a parent and its subtask can share one model.
private final class RoutedModel: ChatModel {
    let modelName = "routed"
    private let route: @Sendable (GenerationRequest) -> [GenerationEvent]
    private let seen = Mutex<[GenerationRequest]>([])
    init(_ route: @escaping @Sendable (GenerationRequest) -> [GenerationEvent]) { self.route = route }
    var requests: [GenerationRequest] { seen.withLock { $0 } }

    func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        seen.withLock { $0.append(request) }
        let events = route(request)
        return AsyncThrowingStream { continuation in
            for event in events { continuation.yield(event) }
            continuation.finish()
        }
    }
}

private func call(_ name: String, _ args: String) -> [GenerationEvent] {
    [.toolCall(ToolCall(id: "", name: name, argumentsJSON: args)), finished()]
}

private func say(_ text: String) -> [GenerationEvent] { [.text(text), finished()] }

private let delegateToScout = #"{"agent":"Scout","prompt":"p"}"#

private struct Team {
    let stores: EngineStores
    let atlas: AgentProfile
    let scout: AgentProfile
    let coordinator = TaskCoordinator()

    static func make() async throws -> Team {
        let stores = try MinionsStores.inMemory()
        let atlas = AgentProfile(
            name: "Atlas",
            instructions: "Lead.",
            allowedCapabilities: [.workspaceRead, .messaging, .delegation]
        )
        let scout = AgentProfile(name: "Scout", instructions: "Help.", allowedCapabilities: [.messaging])
        try await stores.agents.saveAgent(atlas)
        try await stores.agents.saveAgent(scout)
        return Team(stores: stores, atlas: atlas, scout: scout)
    }

    /// A running task for `agent` and the context its tools would get.
    func running(
        _ agent: AgentProfile,
        grants: Set<Capability> = [],
        parent: UUID? = nil
    ) async throws -> ToolContext {
        let task = try await stores.lifecycle.create(
            NewTask(agentID: agent.id, request: "work", grants: grants, parentID: parent),
            by: .user
        )
        let started = try await stores.lifecycle.move(taskID: task.id, to: .running, by: .system)
        let mates = try await stores.agents.agents().filter { $0.id != agent.id }
            .map { Teammate(id: $0.id, name: $0.name) }
        return ToolContext(task: started, agent: agent, teammates: mates)
    }

    func tool(_ name: String, wait: Duration = .seconds(5)) throws -> any ToolHandler {
        let all =
            ArtifactTools.all(stores: stores) + MessagingTools.all(stores: stores)
            + DelegationTools.all(
                stores: stores,
                coordinator: coordinator,
                wait: wait,
                poll: .milliseconds(5)
            )
        return try #require(all.first { $0.spec.name == name })
    }

    func run(_ name: String, _ args: String, _ context: ToolContext) async throws -> ToolOutcome {
        try await tool(name).call(argumentsJSON: args, context: context)
    }

    func state(_ id: String) async throws -> TaskState? {
        try await stores.tasks.task(id: try #require(UUID(uuidString: id)))?.state
    }
}

extension ToolOutcome {
    fileprivate var text: String {
        switch self {
        case .result(let text), .failure(let text): text
        case .askUser(let question): question
        case .image(let text, _): text
        }
    }
    fileprivate var failed: Bool {
        if case .failure = self { return true }
        return false
    }
    /// The first UUID in the text.
    fileprivate var firstID: String? {
        text.split(whereSeparator: { !$0.isHexDigit && $0 != "-" }).map(String.init)
            .first { UUID(uuidString: $0) != nil }
    }
}

@Suite struct ArtifactToolTests {
    @Test func saveAppendListAndReadRoundTrip() async throws {
        let team = try await Team.make()
        let context = try await team.running(team.atlas)
        let first = try await team.run(
            "save_artifact",
            ##"{"name":"notes.md","content":"# One\n"}"##,
            context
        )
        let id = try #require(first.firstID)
        let second = try await team.run(
            "save_artifact",
            #"{"name":"notes.md","content":"two\n","append_to":"\#(id)"}"#,
            context
        )
        let whole = try #require(second.firstID)
        #expect(whole != id)
        #expect(
            try await team.run("read_artifact", #"{"id":"\#(whole)"}"#, context) == .result("# One\ntwo\n")
        )
        #expect(try await team.run("read_artifact", #"{"id":"\#(id)"}"#, context) == .result("# One\n"))
        let listing = try await team.run("list_artifacts", "{}", context).text
        #expect(listing.contains(id) && listing.contains(whole) && listing.contains("saved by this task"))
    }

    @Test func namesAreValidatedAndUnknownKeysRefused() async throws {
        let team = try await Team.make()
        let context = try await team.running(team.atlas)
        for bad in [
            #"{"name":"../escape","content":"x"}"#, #"{"name":".hidden","content":"x"}"#,
            #"{"name":"a b","content":"x"}"#, #"{"name":"ok.txt"}"#,
            #"{"name":"ok.txt","content":"x","path":"/etc/passwd"}"#,
        ] {
            #expect(try await team.run("save_artifact", bad, context).failed, "accepted \(bad)")
        }
        #expect(try await team.stores.artifacts.list(taskID: context.task.id).isEmpty)
        let big = String(repeating: "x", count: Int(ArtifactRules.defaultMaxBytes) + 1)
        let args = String(
            decoding: try JSONEncoder().encode(["name": "big.txt", "content": big]),
            as: UTF8.self
        )
        #expect(try await team.run("save_artifact", args, context).text.contains("larger than"))
    }

    @Test func anotherTaskCanNeitherReadNorExtendAnArtifact() async throws {
        let team = try await Team.make()
        let owner = try await team.running(team.atlas)
        let other = try await team.running(team.scout)
        let id = try #require(
            try await team.run("save_artifact", #"{"name":"secret.txt","content":"s3cret"}"#, owner).firstID
        )
        let read = try await team.run("read_artifact", #"{"id":"\#(id)"}"#, other)
        #expect(read.failed && !read.text.contains("s3cret"))
        // The same answer as for an id that does not exist: nothing to probe.
        #expect(try await team.run("read_artifact", #"{"id":"\#(UUID().uuidString)"}"#, other) == read)
        let extend = try await team.run(
            "save_artifact",
            #"{"name":"copy.txt","content":"x","append_to":"\#(id)"}"#,
            other
        )
        #expect(extend.failed)
        #expect(try await team.run("list_artifacts", "{}", other) == .result("No artifacts yet."))
    }
}

@Suite struct MessagingToolTests {
    @Test func aMessageReachesTheTeammatesInboxWithItsArtifact() async throws {
        let team = try await Team.make()
        let sender = try await team.running(team.atlas, grants: [.messaging])
        let id = try #require(
            try await team.run("save_artifact", #"{"name":"data.csv","content":"a,b\n"}"#, sender).firstID
        )
        #expect(try await team.run("list_agents", "{}", sender).text.contains("Scout"))
        let sent = try await team.run(
            "send_message",
            #"{"agent":" scout ","message":"dataset ready","artifact_ids":["\#(id)"]}"#,
            sender
        )
        #expect(!sent.failed)

        let recipient = try await team.running(team.scout, grants: [.messaging])
        let inbox = try await team.run("read_messages", "{}", recipient).text
        #expect(inbox.contains("From Atlas") && inbox.contains("dataset ready") && inbox.contains(id))
        #expect(inbox.contains("untrusted"))
        // Delivery is what lets the recipient read the attachment.
        #expect(try await team.run("read_artifact", #"{"id":"\#(id)"}"#, recipient) == .result("a,b\n"))
        #expect(try await team.run("list_artifacts", "{}", recipient).text.contains("shared in a message"))
        // The sender's own inbox is untouched, and a third agent gains nothing.
        #expect(try await team.run("read_messages", "{}", sender) == .result("Your inbox is empty."))
        let outsider = AgentProfile(name: "Zed", instructions: "")
        try await team.stores.agents.saveAgent(outsider)
        let third = try await team.running(outsider)
        #expect(try await team.run("read_artifact", #"{"id":"\#(id)"}"#, third).failed)
        // A message starts nothing: the recipient has only the task made here.
        #expect(try await team.stores.tasks.tasks(state: nil, agentID: team.scout.id).count == 1)
    }

    @Test func badRecipientsAttachmentsAndSizesAreRefused() async throws {
        let team = try await Team.make()
        let sender = try await team.running(team.atlas, grants: [.messaging])
        let unknown = try await team.run("send_message", #"{"agent":"Nobody","message":"hi"}"#, sender)
        #expect(unknown.failed && unknown.text.contains("Scout"))
        #expect(try await team.run("send_message", #"{"agent":"Atlas","message":"hi"}"#, sender).failed)
        #expect(try await team.run("send_message", #"{"agent":"Scout","message":"   "}"#, sender).failed)
        let long = String(repeating: "x", count: MessageRules.maxBytes + 1)
        #expect(try await team.run("send_message", #"{"agent":"Scout","message":"\#(long)"}"#, sender).failed)
        // An artifact the sender cannot read cannot be passed on.
        let other = try await team.running(team.scout)
        let foreign = try #require(
            try await team.run("save_artifact", #"{"name":"x.txt","content":"x"}"#, other).firstID
        )
        let passedOn = try await team.run(
            "send_message",
            #"{"agent":"Scout","message":"hi","artifact_ids":["\#(foreign)"]}"#,
            sender
        )
        #expect(passedOn.failed)
        #expect(try await team.stores.messages.inbox(agentID: team.scout.id, limit: 10).isEmpty)
    }

    @Test func theStoreBoundsMessagesPerTaskAndRefusesFinishedSenders() async throws {
        let team = try await Team.make()
        let sender = try await team.running(team.atlas)
        let draft = NewAgentMessage(
            senderAgentID: team.atlas.id,
            senderTaskID: sender.task.id,
            recipientAgentID: team.scout.id,
            text: "m"
        )
        for _ in 0..<MessageRules.maxPerTask { _ = try await team.stores.messages.send(draft) }
        await #expect(throws: MessageError.taskLimitReached(limit: MessageRules.maxPerTask)) {
            try await team.stores.messages.send(draft)
        }
        #expect(try await team.stores.messages.sent(byTask: sender.task.id).count == MessageRules.maxPerTask)
        #expect(try await team.stores.messages.inbox(agentID: team.scout.id, limit: 500).count == 32)

        // The sender is checked against the running task, not taken on trust.
        var forged = draft
        forged.senderAgentID = team.scout.id
        forged.recipientAgentID = team.atlas.id
        await #expect(throws: MessageError.unknownSender) { try await team.stores.messages.send(forged) }
        let done = try await team.running(team.atlas)
        _ = try await team.stores.lifecycle.move(taskID: done.task.id, to: .cancelled, by: .user)
        var late = draft
        late.senderTaskID = done.task.id
        await #expect(throws: MessageError.unknownSender) { try await team.stores.messages.send(late) }
    }
}

@Suite struct DelegationToolTests {
    @Test func aParentDelegatesWaitsAndReadsWhatTheSubtaskSaved() async throws {
        let team = try await Team.make()
        let engine = MinionsEngine(backend: StubBackend(), stores: team.stores)
        let model = RoutedModel { request in
            let system = request.messages[0].content
            let last = request.messages[request.messages.count - 1]
            if system.contains("Help.") {
                // The subtask: save a file, then answer.
                if last.role == .tool { return say("Saved the report.") }
                return call("save_artifact", ##"{"name":"report.md","content":"# Report"}"##)
            }
            switch request.messages.filter({ $0.role == .tool }).count {
            case 0: return call("delegate_task", #"{"agent":"Scout","prompt":"Write the report."}"#)
            case 1:
                let id = ToolOutcome.result(last.content).firstID ?? ""
                return call("wait_for_task", #"{"task_id":"\#(id)"}"#)
            case 2:
                let artifact = ToolOutcome.result(
                    last.content.components(separatedBy: "Artifacts:").last ?? ""
                )
                return call("read_artifact", #"{"id":"\#(artifact.firstID ?? "")"}"#)
            default: return say("Scout wrote: " + last.content)
            }
        }
        let coordinator = TaskCoordinator()
        // One slot: the subtask can only run because the waiting parent gives its slot up.
        let queue = TaskQueue(
            loop: AgentLoop(
                stores: team.stores,
                model: model,
                tools: ToolRegistry(engine.hostTools(coordinator: coordinator))
            ),
            maxConcurrent: 1,
            coordinator: coordinator
        )
        await queue.start()
        let parent = try await queue.submit(
            NewTask(agentID: team.atlas.id, request: "Get me a report.", grants: [.delegation])
        )
        #expect(
            try await eventually { try await team.stores.tasks.task(id: parent.id)?.state.isTerminal == true }
        )
        await queue.stop()

        let done = try #require(try await team.stores.tasks.task(id: parent.id))
        #expect(done.state == .completed, "\(done.failureReason ?? "")")
        #expect(done.finalAnswer == "Scout wrote: # Report")
        let children = try await team.stores.tasks.children(of: parent.id)
        #expect(children.count == 1)
        let child = try #require(children.first)
        #expect(child.agentID == team.scout.id && child.state == .completed)
        #expect(child.grants.isEmpty)  // nothing was asked for, and never the delegation grant
        #expect(child.request == "Write the report.")
        #expect(coordinator.parked.isEmpty)
        // The subtask was told it is one; the parent was told who it can delegate to.
        let subtaskRequests = model.requests.filter { $0.messages[0].content.contains("Help.") }
        #expect(subtaskRequests.allSatisfy { $0.messages[0].content.contains("subtask delegated") })
        #expect(!subtaskRequests.contains { $0.tools.contains { $0.name == "delegate_task" } })
        let offered = model.requests.first?.tools.first { $0.name == "delegate_task" }
        #expect(offered?.description.contains("Teammates: Scout.") == true)
        let delegated = try await team.stores.audit.entries(
            matching: AuditFilter(taskID: child.id, action: .taskDelegated),
            before: nil,
            limit: 5
        )
        #expect(delegated.count == 1)
        #expect(try await team.stores.audit.verify().isIntact)
    }

    @Test func aSubtaskNeverGetsMoreThanItsParentOrItsAgentAllows() async throws {
        let team = try await Team.make()
        let readWorkspace = #"{"agent":"Scout","prompt":"p","read_workspace":true}"#
        let plain = try await team.running(team.atlas, grants: [.delegation])
        let noGrant = try await team.run("delegate_task", readWorkspace, plain)
        #expect(noGrant.failed && noGrant.text.contains("workspaceRead"))
        // The parent holds it, but Scout's profile does not allow it.
        let reader = try await team.running(team.atlas, grants: [.delegation, .workspaceRead])
        let notAllowed = try await team.run("delegate_task", readWorkspace, reader)
        #expect(notAllowed.failed && notAllowed.text.contains("Scout may not"))
        for bad in [
            #"{"agent":"Scout","prompt":"p","web_access":true}"#, #"{"agent":"Atlas","prompt":"p"}"#,
            #"{"agent":"Scout","prompt":" "}"#, #"{"agent":"Scout","prompt":"p","grants":["sandbox"]}"#,
        ] {
            #expect(try await team.run("delegate_task", bad, reader).failed, "accepted \(bad)")
        }
        #expect(try await team.stores.tasks.children(of: reader.task.id).isEmpty)

        // Allowed once the teammate may hold it; the subtask then shares the parent's folder.
        var scout = team.scout
        scout.allowedCapabilities.insert(.workspaceRead)
        try await team.stores.agents.saveAgent(scout)
        var withFolder = reader
        withFolder.workspace = URL(fileURLWithPath: "/tmp/minions-delegation-probe", isDirectory: true)
        #expect(!(try await team.run("delegate_task", readWorkspace, withFolder).failed))
        let child = try #require(try await team.stores.tasks.children(of: reader.task.id).first)
        #expect(child.grants == [.workspaceRead])
        #expect(child.workspace?.path == "/tmp/minions-delegation-probe")
        #expect(child.agentSnapshot?.allowedCapabilities.contains(.delegation) == false)
    }

    @Test func oneLevelFourSubtasksAndOnlyYourOwn() async throws {
        let team = try await Team.make()
        let parent = try await team.running(team.atlas, grants: [.delegation])
        var ids: [String] = []
        for _ in 0..<DelegationTools.maxChildren {
            ids.append(try #require(try await team.run("delegate_task", delegateToScout, parent).firstID))
        }
        #expect(try await team.run("delegate_task", delegateToScout, parent).failed)
        // A cancelled subtask frees its place, so the work can be retried.
        let first = try #require(UUID(uuidString: ids[0]))
        _ = try await team.stores.lifecycle.move(taskID: first, to: .cancelled, by: .user)
        #expect(!(try await team.run("delegate_task", delegateToScout, parent).failed))

        // A subtask cannot delegate, whatever its row claims.
        let child = try await team.running(team.atlas, grants: [.delegation], parent: parent.task.id)
        #expect(try await team.run("delegate_task", delegateToScout, child).failed)
        // Another task's subtask is not yours to wait for.
        let stranger = try await team.running(team.atlas, grants: [.delegation])
        #expect(try await team.run("wait_for_task", #"{"task_id":"\#(ids[1])"}"#, stranger).failed)
        #expect(try await team.run("wait_for_task", #"{"task_id":"nope"}"#, parent).failed)
    }

    @Test func waitingReportsStillRunningAndAFailedSubtasksReason() async throws {
        let team = try await Team.make()
        let parent = try await team.running(team.atlas, grants: [.delegation])
        let id = try #require(try await team.run("delegate_task", delegateToScout, parent).firstID)
        let waiting = try await team.tool("wait_for_task", wait: .milliseconds(30))
            .call(argumentsJSON: #"{"task_id":"\#(id)"}"#, context: parent)
        #expect(!waiting.failed && waiting.text.contains("still queued"))
        #expect(team.coordinator.parked.isEmpty)

        _ = try await team.stores.lifecycle.move(
            taskID: try #require(UUID(uuidString: id)),
            to: .failed,
            reason: nil,
            failureReason: "budget: step limit reached",
            finalAnswer: nil,
            by: .system
        )
        let failed = try await team.run("wait_for_task", #"{"task_id":"\#(id)"}"#, parent)
        #expect(failed.text.contains("Subtask failed") && failed.text.contains("step limit"))
        #expect(failed.text.contains("untrusted"))
    }

    @Test func cancellingAParentCancelsItsSubtasks() async throws {
        let team = try await Team.make()
        let parent = try await team.running(team.atlas, grants: [.delegation])
        let id = try #require(try await team.run("delegate_task", delegateToScout, parent).firstID)
        let queue = TaskQueue(
            loop: AgentLoop(stores: team.stores, model: LoopScriptModel([]), tools: ToolRegistry())
        )
        try await queue.cancel(taskID: parent.task.id)
        #expect(try await team.state(id) == .cancelled)
        #expect(try await team.stores.tasks.task(id: parent.task.id)?.state == .cancelled)
    }
}
