import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Testing

// RT-015 / RT-016 (UI part, p6-pages): every artifact and message newest first for the pages,
// Stage into a stopped task's isolated copy for review, Save as… with the SHA checked.

private struct Desk {
    let stores: EngineStores
    let agent: AgentProfile
    let other: AgentProfile

    static func make() async throws -> Desk {
        let stores = try MinionsStores.inMemory()
        let agent = AgentProfile(name: "Scout", instructions: "", allowedCapabilities: [.messaging])
        let other = AgentProfile(name: "Atlas", instructions: "", allowedCapabilities: [.messaging])
        try await stores.agents.saveAgent(agent)
        try await stores.agents.saveAgent(other)
        return Desk(stores: stores, agent: agent, other: other)
    }

    func task(_ state: TaskState = .completed, copy: Bool = true) async throws -> TaskRecord {
        var task = try await stores.lifecycle.create(
            NewTask(agentID: agent.id, request: "work", grants: []),
            by: .user
        )
        if copy {
            try await stores.workspaceCopies.save(
                WorkspaceCopy(
                    taskID: task.id,
                    root: "/tmp/ws",
                    rootDevice: 1,
                    rootInode: 2,
                    baseline: ["README.md": "hi\n"]
                )
            )
        }
        if state != .queued {
            task = try await stores.lifecycle.move(taskID: task.id, to: .running, by: .system)
        }
        if state != .queued && state != .running {
            task = try await stores.lifecycle.move(
                taskID: task.id,
                to: state,
                reason: state == .waiting ? .user : nil,
                failureReason: state == .failed ? "x" : nil,
                finalAnswer: nil,
                by: .system
            )
        }
        return task
    }

    func artifact(_ text: String, name: String = "notes.md", task: TaskRecord) async throws -> ArtifactRecord
    {
        try await stores.artifacts.put(
            Data(text.utf8),
            draft: ArtifactDraft(name: name, taskID: task.id, agentID: agent.id)
        )
    }

    var actions: ArtifactActions { ArtifactActions(stores: stores) }
}

@Suite struct ArtifactActionsTests {
    @Test func recentArtifactsSpanTasksNewestFirst() async throws {
        let desk = try await Desk.make()
        let first = try await desk.task()
        let second = try await desk.task()
        let a = try await desk.artifact("a", name: "a.md", task: first)
        let b = try await desk.artifact("b", name: "b.md", task: second)
        let c = try await desk.artifact("c", name: "c.md", task: first)

        let all = try await desk.stores.artifacts.recent(limit: 10)
        #expect(all.map(\.id) == [c.id, b.id, a.id])
        #expect(try await desk.stores.artifacts.recent(limit: 2).map(\.id) == [c.id, b.id])
    }

    @Test func recentMessagesSpanAgentsNewestFirst() async throws {
        let desk = try await Desk.make()
        let task = try await desk.task(.running)
        let one = try await desk.stores.messages.send(
            NewAgentMessage(
                senderAgentID: desk.agent.id,
                senderTaskID: task.id,
                recipientAgentID: desk.other.id,
                text: "one"
            )
        )
        let two = try await desk.stores.messages.send(
            NewAgentMessage(
                senderAgentID: desk.agent.id,
                senderTaskID: task.id,
                recipientAgentID: desk.other.id,
                text: "two"
            )
        )
        #expect(try await desk.stores.messages.recent(limit: 10).map(\.id) == [two.id, one.id])
        #expect(try await desk.stores.messages.recent(limit: 1).map(\.id) == [two.id])
    }

    @Test func stagingAddsTheFileToTheStoppedTasksCopyForReview() async throws {
        let desk = try await Desk.make()
        let task = try await desk.task(.completed)
        let artifact = try await desk.artifact("# Findings\n", task: task)
        let before = try #require(try await desk.stores.workspaceCopies.copy(taskID: task.id))

        let copy = try await desk.actions.stage(artifactID: artifact.id, as: "docs/findings.md")

        #expect(copy.files["docs/findings.md"] == "# Findings\n")
        #expect(copy.files["README.md"] == "hi\n")
        #expect(copy.revision != before.revision)
        let detail = try #require(try await desk.stores.tasks.detail(id: task.id))
        #expect(
            detail.steps.last?.content == "You staged the artifact notes.md as docs/findings.md for review."
        )
        let audit = try await desk.stores.audit.entries(
            matching: AuditFilter(taskID: task.id, action: .artifactStaged),
            before: nil,
            limit: 5
        )
        #expect(audit.map(\.outcome) == [.ok])
        #expect(audit.first?.actor == .user)
    }

    @Test func stagingRefusesWhatReviewCouldNotHandleSafely() async throws {
        let desk = try await Desk.make()
        let running = try await desk.task(.running)
        let waiting = try await desk.task(.waiting)
        let noCopy = try await desk.task(.completed, copy: false)
        let done = try await desk.task(.completed)

        func refusal(_ artifact: ArtifactRecord, _ path: String) async -> ArtifactActionError? {
            do {
                _ = try await desk.actions.stage(artifactID: artifact.id, as: path)
                return nil
            } catch let error as ArtifactActionError {
                return error
            } catch {
                return .notFound
            }
        }

        #expect(await refusal(try await desk.artifact("x", task: running), "x.md") == .taskNotStopped)
        #expect(await refusal(try await desk.artifact("x", task: waiting), "x.md") == .taskNotStopped)
        #expect(await refusal(try await desk.artifact("x", task: noCopy), "x.md") == .noIsolatedCopy)
        let ok = try await desk.artifact("x", task: done)
        #expect(await refusal(ok, "../x.md") == .badPath)
        #expect(await refusal(ok, "/etc/x") == .badPath)
        #expect(await refusal(ok, "") == .badPath)
        let binary = try await desk.stores.artifacts.put(
            Data([0xFF, 0xFE, 0x00, 0x01]),
            draft: ArtifactDraft(
                name: "blob.bin",
                mediaType: "application/octet-stream",
                taskID: done.id,
                agentID: desk.agent.id
            )
        )
        #expect(await refusal(binary, "blob.bin") == .notText)

        _ = try await desk.stores.workspaceCopies.update(taskID: done.id) { $0.applied.insert("README.md") }
        #expect(await refusal(ok, "README.md") == .alreadyApplied)
        // A refused stage leaves no audit entry behind.
        let audit = try await desk.stores.audit.entries(
            matching: AuditFilter(action: .artifactStaged),
            before: nil,
            limit: 5
        )
        #expect(audit.isEmpty)
    }

    @Test func saveAsWritesTheVerifiedBytesAndAudits() async throws {
        let desk = try await Desk.make()
        let task = try await desk.task()
        let artifact = try await desk.artifact("report body", task: task)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("minions-save-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("report.md")

        try await desk.actions.save(artifactID: artifact.id, to: target)

        #expect(try String(contentsOf: target, encoding: .utf8) == "report body")
        let audit = try await desk.stores.audit.entries(
            matching: AuditFilter(action: .artifactExported),
            before: nil,
            limit: 5
        )
        #expect(audit.count == 1 && audit.first?.taskID == task.id)
    }

    @Test func previewReadsTheVerifiedContent() async throws {
        let desk = try await Desk.make()
        let task = try await desk.task()
        let artifact = try await desk.artifact("hello", task: task)
        #expect(try await desk.actions.content(artifactID: artifact.id) == Data("hello".utf8))
        await #expect(throws: ArtifactActionError.notFound) {
            try await desk.actions.content(artifactID: UUID())
        }
    }
}
