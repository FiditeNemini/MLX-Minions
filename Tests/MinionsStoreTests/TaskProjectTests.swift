import Foundation
import MinionsCore
import MinionsEngine
import Testing

@testable import MinionsStore

// UAT 26 Nov: tasks filed under projects; set, cleared, renamed, inherited.

@Suite struct TaskProjectTests {
    private func rig() async throws -> (GRDBTaskStore, AgentProfile) {
        let store = GRDBTaskStore(database: try MinionsDatabase.inMemory())
        let agent = AgentProfile(name: "Atlas", instructions: "")
        try await store.saveAgent(agent)
        return (store, agent)
    }

    @Test func namesAreTrimmedOneLineAndShort() throws {
        #expect(try TaskProject.normalize("  Stuff  ") == "Stuff")
        #expect(try TaskProject.normalize("   ") == nil)
        #expect(try TaskProject.normalize(nil) == nil)
        #expect(throws: TaskProjectError.self) { try TaskProject.normalize("a\nb") }
        #expect(throws: TaskProjectError.self) {
            try TaskProject.normalize(String(repeating: "x", count: 61))
        }
    }

    @Test func aNewTaskKeepsItsProjectAndSubtasksInheritIt() async throws {
        let (store, agent) = try await rig()
        let parent = try await store.createTask(NewTask(agentID: agent.id, request: "a", project: " News "))
        #expect(parent.project == "News")
        let child = try await store.createTask(NewTask(agentID: agent.id, request: "b", parentID: parent.id))
        #expect(child.project == "News")
        let other = try await store.createTask(
            NewTask(agentID: agent.id, request: "c", parentID: parent.id, project: "Own")
        )
        #expect(other.project == "Own")
    }

    @Test func aFollowUpTakesTheEarlierTasksProject() async throws {
        let (store, agent) = try await rig()
        let earlier = try await store.createTask(NewTask(agentID: agent.id, request: "a", project: "News"))
        _ = try await store.transition(taskID: earlier.id, to: .cancelled)
        let next = try await store.createTask(
            NewTask(agentID: agent.id, request: "more", continuesTaskID: earlier.id)
        )
        #expect(next.project == "News")
    }

    @Test func setClearAndRename() async throws {
        let (store, agent) = try await rig()
        let a = try await store.createTask(NewTask(agentID: agent.id, request: "a"))
        let b = try await store.createTask(NewTask(agentID: agent.id, request: "b", project: "Old"))
        let updatedAt = a.updatedAt
        let filed = try await store.setProject(taskID: a.id, "Old")
        #expect(filed.project == "Old")
        #expect(filed.updatedAt == updatedAt)  // filing isn't a status change
        #expect(try await store.renameProject("Old", to: "New") == 2)
        #expect(try await store.task(id: b.id)?.project == "New")
        #expect(try await store.setProject(taskID: a.id, "  ").project == nil)
        #expect(try await store.renameProject("New", to: nil) == 1)
        #expect(try await store.task(id: b.id)?.project == nil)
        await #expect(throws: TaskProjectError.self) { try await store.setProject(taskID: a.id, "x\ny") }
        let missing = UUID()
        await #expect(throws: TaskStoreError.taskNotFound(missing)) {
            try await store.setProject(taskID: missing, "P")
        }
    }
}

// rt-006 (D-076): images on user messages are stored and read back; never on other roles.
@Suite struct MessageImageTests {
    @Test func userMessageImagesRoundTripAndOthersAreRefused() async throws {
        let store = GRDBTaskStore(database: try MinionsDatabase.inMemory())
        let agent = AgentProfile(name: "Atlas", instructions: "")
        try await store.saveAgent(agent)
        let task = try await store.createTask(NewTask(agentID: agent.id, request: "look"))
        let picture = ChatImage(
            file: URL(fileURLWithPath: "/tmp/a.png"),
            mediaType: "image/png",
            width: 2,
            height: 3,
            source: "attached"
        )
        _ = try await store.appendMessage(
            taskID: task.id,
            role: .user,
            content: "see",
            toolCallID: nil,
            toolCalls: [],
            images: [picture]
        )
        let messages = try #require(try await store.detail(id: task.id)).messages
        #expect(messages.last?.images == [picture])
        #expect(messages.last?.chatMessage.images == [picture])
        await #expect(throws: TaskStoreError.self) {
            try await store.appendMessage(
                taskID: task.id,
                role: .assistant,
                content: "x",
                toolCallID: nil,
                toolCalls: [],
                images: [picture]
            )
        }
    }
}
