import Foundation
import GRDB
import MinionsCore
import MinionsEngine
import Testing

@testable import MinionsStore

// OB-001: durable, ordered, content-free status events with replay and live follow.

private func event(
    _ state: TaskState = .running,
    task: UUID = UUID(),
    reason: WaitReason? = nil,
    tokens: Int = 0
) -> StatusEvent {
    StatusEvent(
        taskID: task,
        agentID: UUID(),
        state: state,
        reason: reason,
        timestamp: Date(timeIntervalSince1970: 1_000),
        tokens: tokens
    )
}

/// Takes exactly `count` events from a stream (then stops it).
private func take(_ count: Int, from stream: AsyncThrowingStream<StatusEvent, any Error>) async throws
    -> [StatusEvent]
{
    var out: [StatusEvent] = []
    guard count > 0 else { return out }
    for try await next in stream {
        out.append(next)
        if out.count == count { break }
    }
    return out
}

private struct Boom: Error {}

@Suite struct StatusOutboxTests {
    private func outbox(retention: StatusRetention = StatusRetention()) throws -> GRDBStatusOutbox {
        GRDBStatusOutbox(database: try .inMemory(), retention: retention)
    }

    @Test func enqueueAssignsIncreasingSequencesAndRoundTripsEveryField() async throws {
        let box = try outbox()
        let parent = UUID()
        let sent = StatusEvent(
            taskID: UUID(),
            agentID: UUID(),
            parentID: parent,
            event: .waiting,
            state: .waiting,
            reason: .modelSlot,
            timestamp: Date(timeIntervalSince1970: 1_234.5),
            toolCalls: 3,
            tokens: 99
        )
        let first = try await box.enqueue(sent)
        let second = try await box.enqueue(event())
        #expect(first.sequence == 1 && second.sequence == 2)
        let read = try await box.events(after: 0, limit: 10)
        #expect(read.map(\.sequence) == [1, 2])
        var expected = sent
        expected.sequence = 1
        #expect(read[0] == expected)
        #expect(try await box.latestSequence() == 2)
    }

    @Test func eventsAfterIsPagedAndBounded() async throws {
        let box = try outbox()
        for _ in 0..<10 { _ = try await box.enqueue(event()) }
        #expect(try await box.events(after: 0, limit: 4).map(\.sequence) == [1, 2, 3, 4])
        #expect(try await box.events(after: 4, limit: 4).map(\.sequence) == [5, 6, 7, 8])
        #expect(try await box.events(after: 8, limit: 4).map(\.sequence) == [9, 10])
        #expect(try await box.events(after: 10, limit: 4).isEmpty)
        #expect(try await box.events(after: 0, limit: 0).count == 1)  // clamped up
        #expect(try await box.events(after: .max, limit: 5).isEmpty)
    }

    @Test func sequencesAreGaplessAndOrderedUnderConcurrentEnqueues() async throws {
        let box = try outbox()
        let n = 60
        let assigned = try await withThrowingTaskGroup(of: UInt64.self) { group in
            for _ in 0..<n { group.addTask { try await box.enqueue(event()).sequence } }
            return try await group.reduce(into: [UInt64]()) { $0.append($1) }
        }
        #expect(Set(assigned) == Set(1...UInt64(n)))
        let stored = try await box.events(after: 0, limit: 1000).map(\.sequence)
        #expect(stored == (1...UInt64(n)).map { $0 })
    }

    @Test func aLateSubscriberReplaysThenFollowsWithNoGapOrDuplicate() async throws {
        let box = try outbox()
        for _ in 0..<150 { _ = try await box.enqueue(event()) }  // more than one page
        let stream = box.subscribe(after: 0)
        let writer = Task {
            for _ in 0..<50 { _ = try await box.enqueue(event()) }
        }
        let got = try await take(200, from: stream)
        try await writer.value
        #expect(got.map(\.sequence) == (1...200).map { UInt64($0) })
    }

    @Test func subscribingAfterASequenceSkipsEarlierEvents() async throws {
        let box = try outbox()
        for _ in 0..<5 { _ = try await box.enqueue(event()) }
        let latest = try await box.latestSequence()
        let stream = box.subscribe(after: latest)
        _ = try await box.enqueue(event())
        #expect(try await take(1, from: stream).map(\.sequence) == [6])
    }

    @Test func twoSubscribersEachGetEverything() async throws {
        let box = try outbox()
        _ = try await box.enqueue(event())
        let a = box.subscribe(after: 0)
        let b = box.subscribe(after: 0)
        async let first = take(30, from: a)
        async let second = take(30, from: b)
        for _ in 0..<29 { _ = try await box.enqueue(event()) }
        let (x, y) = try await (first, second)
        let expected = (1...30).map { UInt64($0) }
        #expect(x.map(\.sequence) == expected)
        #expect(y.map(\.sequence) == expected)
    }

    @Test func aSlowSubscriberLosesNothingAndCanResumeFromItsLastSequence() async throws {
        let box = try outbox()
        let stream = box.subscribe(after: 0)
        for _ in 0..<250 { _ = try await box.enqueue(event()) }  // written while nobody reads
        let firstBatch = try await take(120, from: stream)
        let resumed = try await take(130, from: box.subscribe(after: firstBatch.last!.sequence))
        #expect((firstBatch + resumed).map(\.sequence) == (1...250).map { UInt64($0) })
    }

    @Test func aSubscriberBehindRetentionResumesAtTheOldestRetainedEvent() async throws {
        let box = try outbox(retention: StatusRetention(maxEvents: 5))
        for _ in 0..<12 { _ = try await box.enqueue(event()) }
        #expect(try await box.events(after: 0, limit: 100).map(\.sequence) == [8, 9, 10, 11, 12])
        #expect(try await take(5, from: box.subscribe(after: 2)).map(\.sequence) == [8, 9, 10, 11, 12])
        // Pruned sequences are never reused.
        #expect(try await box.enqueue(event()).sequence == 13)
    }

    @Test func pruneByCountAndByAge() async throws {
        let box = try outbox(retention: StatusRetention(maxEvents: 1000))
        for _ in 0..<10 { _ = try await box.enqueue(event()) }
        #expect(try await box.prune(StatusRetention(maxEvents: 4)) == 6)
        #expect(try await box.events(after: 0, limit: 100).count == 4)
        // The fixture timestamps are in 1970, so any age cut removes them all.
        #expect(try await box.prune(StatusRetention(maxEvents: 1000, maxAge: 60)) == 4)
        #expect(try await box.events(after: 0, limit: 100).isEmpty)
        #expect(try await box.latestSequence() == 10)
    }

    @Test func forgetRemovesOnlyThatTasksEvents() async throws {
        let box = try outbox()
        let gone = UUID()
        _ = try await box.enqueue(event(task: gone))
        _ = try await box.enqueue(event())
        _ = try await box.enqueue(event(task: gone))
        try await box.forget(task: gone)
        let left = try await box.events(after: 0, limit: 10)
        #expect(left.map(\.sequence) == [2])
    }

    @Test func aWaitingReasonIsStoredAndOptional() async throws {
        let box = try outbox()
        _ = try await box.enqueue(event(.waiting, reason: .modelSlot))
        _ = try await box.enqueue(event(.waiting, reason: .user))
        _ = try await box.enqueue(event(.waiting))
        #expect(try await box.events(after: 0, limit: 10).map(\.reason) == [.modelSlot, .user, nil])
    }

    @Test func eventsSurviveReopeningAFileDatabaseAndReplay() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("minions-outbox-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("minions.sqlite")
        let task = UUID()
        do {
            let box = GRDBStatusOutbox(database: try MinionsDatabase(url: url))
            _ = try await box.enqueue(event(.queued, task: task))
            _ = try await box.enqueue(event(.running, task: task))
        }
        let reopened = GRDBStatusOutbox(database: try MinionsDatabase(url: url))
        #expect(try await take(2, from: reopened.subscribe(after: 0)).map(\.state) == [.queued, .running])
        #expect(try await reopened.enqueue(event()).sequence == 3)
    }

    @Test func aRolledBackTransactionPublishesNothingAndLeavesNoGap() async throws {
        let db = try MinionsDatabase.inMemory()
        let box = GRDBStatusOutbox(database: db)
        let stream = box.subscribe(after: 0)
        await #expect(throws: Boom.self) {
            try await db.writer.write { db in
                _ = try GRDBStatusOutbox.enqueue(event(), in: db, publishingTo: box)
                throw Boom()
            }
        }
        #expect(try await box.events(after: 0, limit: 10).isEmpty)
        #expect(try await box.latestSequence() == 0)
        _ = try await box.enqueue(event(.completed))
        let got = try await take(1, from: stream)
        #expect(got.map(\.sequence) == [1])
        #expect(got.map(\.state) == [.completed])
    }

    @Test func aCommittedTransactionalEnqueueWakesSubscribersAfterCommit() async throws {
        let db = try MinionsDatabase.inMemory()
        let box = GRDBStatusOutbox(database: db)
        let stream = box.subscribe(after: 0)
        async let got = take(2, from: stream)
        try await db.writer.write { db in
            try GRDBStatusOutbox.enqueue(event(.queued), in: db, publishingTo: box)
            try GRDBStatusOutbox.enqueue(event(.running), in: db, publishingTo: box)
        }
        #expect(try await got.map(\.sequence) == [1, 2])
    }

    @Test func cancellingASubscriberEndsItsStreamAndFreesIt() async throws {
        let box = try outbox()
        let stream = box.subscribe(after: 0)
        let consumer = Task { () -> Int in
            var count = 0
            for try await _ in stream { count += 1 }
            return count
        }
        // Wait (by condition, not by time) until the consumer is parked waiting for events.
        while box.parkedSubscribers == 0 { await Task.yield() }
        consumer.cancel()
        #expect(try await consumer.value == 0)
        #expect(box.parkedSubscribers == 0)
    }

    @Test func aCorruptRowIsRejectedAtTheBoundary() async throws {
        let db = try MinionsDatabase.inMemory()
        let box = GRDBStatusOutbox(database: db)
        try await db.writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO status_events (task_id, agent_id, event, state, timestamp)
                    VALUES ('not-a-uuid', ?, 'started', 'running', 0)
                    """,
                arguments: [UUID().uuidString]
            )
        }
        await #expect(throws: StatusOutboxError.corruptRow(sequence: 1)) {
            try await box.events(after: 0, limit: 10)
        }
    }

    @Test func theTableHasNoFreeTextColumnsAndNoForeignKeys() throws {
        let db = try MinionsDatabase.inMemory()
        try db.writer.read { db in
            let columns = try Row.fetchAll(db, sql: "PRAGMA table_info(status_events)")
            let names = Set(columns.map { $0["name"] as String })
            #expect(
                names == [
                    "sequence", "task_id", "agent_id", "parent_id", "event", "state", "reason",
                    "tool_calls", "tokens", "timestamp",
                ]
            )
            #expect(try Row.fetchAll(db, sql: "PRAGMA foreign_key_list(status_events)").isEmpty)
        }
    }
}
