import Foundation
import Testing

@testable import MinionsCore

// OB-001: the status envelope is content-free by construction.

@Suite struct StatusEventTests {
    private let task = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private let agent = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    private let parent = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!

    private func keys(of event: StatusEvent) throws -> Set<String> {
        let data = try JSONEncoder().encode(event)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return Set(object.keys)
    }

    @Test func fullyPopulatedEnvelopeHasExactlyTheAllowedKeys() throws {
        let event = StatusEvent(
            sequence: 7,
            taskID: task,
            agentID: agent,
            parentID: parent,
            event: .waiting,
            state: .waiting,
            reason: .modelSlot,
            timestamp: Date(timeIntervalSince1970: 1),
            toolCalls: 2,
            tokens: 30
        )
        #expect(
            try keys(of: event) == [
                "id", "version", "kind", "taskId", "agentId", "parentId", "sequence", "event", "status",
                "reason", "timestamp", "toolCalls", "tokens",
            ]
        )
        let minimal = StatusEvent(taskID: task, agentID: agent, state: .running, timestamp: Date())
        #expect(try keys(of: minimal).isSubset(of: try keys(of: event)))
        #expect(try keys(of: minimal).contains("reason") == false)
    }

    @Test func everyEncodedValueIsAnIdNumberOrEnumeratedLabel() throws {
        let event = StatusEvent(
            sequence: 3,
            taskID: task,
            agentID: agent,
            event: .tool,
            state: .running,
            timestamp: Date(timeIntervalSince1970: 5)
        )
        let data = try JSONEncoder().encode(event)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = object.values.compactMap { $0 as? String }
        let allowed: Set<String> = [
            event.id, StatusEvent.envelopeKind, task.uuidString, agent.uuidString,
            StatusEventKind.tool.rawValue, TaskState.running.rawValue,
        ]
        #expect(Set(strings).isSubset(of: allowed))
        #expect(event.id == "status-11111111-1111-1111-1111-111111111111-3")
        #expect(object["version"] as? Int == 2)
        #expect(object["kind"] as? String == "task-status")
    }

    @Test func roundTrips() throws {
        let event = StatusEvent(
            sequence: 9,
            taskID: task,
            agentID: agent,
            parentID: parent,
            event: .question,
            state: .waiting,
            reason: .user,
            timestamp: Date(timeIntervalSince1970: 100),
            toolCalls: 1,
            tokens: 4
        )
        let decoded = try JSONDecoder().decode(StatusEvent.self, from: JSONEncoder().encode(event))
        #expect(decoded == event)
    }

    @Test func aV2EnvelopeWithoutTheReasonOrOptionalFieldsStillDecodes() throws {
        let json = """
            {"id":"status-x-1","version":2,"kind":"task-status",
             "taskId":"\(task.uuidString)","agentId":"\(agent.uuidString)",
             "sequence":1,"status":"waiting","timestamp":0}
            """
        let decoded = try JSONDecoder().decode(StatusEvent.self, from: Data(json.utf8))
        #expect(decoded.reason == nil)
        #expect(decoded.parentID == nil)
        #expect(decoded.event == .waiting)
        #expect(decoded.toolCalls == 0 && decoded.tokens == 0)
        #expect(decoded.version == 2)
    }

    @Test func anUnknownReasonIsRejectedNotCoercedToText() {
        let json = """
            {"version":2,"taskId":"\(task.uuidString)","agentId":"\(agent.uuidString)",
             "sequence":1,"status":"waiting","reason":"my secret prompt","timestamp":0}
            """
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(StatusEvent.self, from: Data(json.utf8))
        }
    }

    @Test func defaultEventFollowsTheState() {
        func kind(_ state: TaskState) -> StatusEventKind {
            StatusEvent(taskID: task, agentID: agent, state: state, timestamp: Date()).event
        }
        #expect(kind(.queued) == .queued)
        #expect(kind(.running) == .started)
        #expect(kind(.waiting) == .waiting)
        #expect(kind(.failed) == .finished)
    }
}
