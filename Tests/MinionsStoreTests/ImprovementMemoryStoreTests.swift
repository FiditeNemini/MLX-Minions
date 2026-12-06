import Foundation
import MinionsCore
import MinionsEngine
import Testing

@testable import MinionsStore

// SE-001 (D-082): the improvement memory lives in minions.sqlite with everything else.

@Suite struct ImprovementMemoryStoreTests {
    private let agent = UUID()

    private func attempt(
        _ cause: String,
        _ change: String,
        passed: Int,
        decision: ImprovementDecision = .discarded,
        scope: ImprovementScope? = nil
    ) -> NewImprovementAttempt {
        NewImprovementAttempt(
            scope: scope ?? .agent(agent),
            rootCause: cause,
            target: .instructions,
            change: change,
            prediction: ImprovementPrediction(expectFixed: [UUID()]),
            observed: ImprovementObservation(basePassed: 1, passed: passed, total: 3, fixed: [], broken: []),
            decision: decision,
            provenance: ImprovementProvenance(
                proposerModel: "Ornith-9B",
                workerModel: "Ornith-9B",
                evaluation: "answer key",
                round: 1
            )
        )
    }

    @Test func attemptsGroupUnderTheirCauseAndComeBackNewestFirst() async throws {
        let store = GRDBImprovementMemoryStore(database: try MinionsDatabase.inMemory())
        let first = try await store.record([attempt("Answers spell numbers out", "Say digits", passed: 2)])
        _ = try await store.record([attempt(" answers spell  numbers out.", "Digits only", passed: 1)])
        _ = try await store.record([attempt("Too wordy", "Be brief", passed: 1)])
        _ = try await store.record([attempt("Other agent", "x", passed: 1, scope: .agent(UUID()))])

        let memory = try await store.memory(scope: .agent(agent), limit: 10)
        #expect(memory.map(\.hypothesis.rootCause) == ["Too wordy", "Answers spell numbers out"])
        #expect(memory[1].attempts.map(\.change) == ["Digits only", "Say digits"])
        #expect(memory[1].attempts.last?.prediction.expectFixed.count == 1)
        #expect(memory[1].attempts.last?.provenance.proposerModel == "Ornith-9B")
        #expect(first.count == 1)
        #expect(try await store.memory(scope: .agent(agent), limit: 1).count == 1)
    }

    @Test func acceptingAnAttemptConfirmsItsCause() async throws {
        let store = GRDBImprovementMemoryStore(database: try MinionsDatabase.inMemory())
        let ids = try await store.record([
            attempt("Answers spell numbers out", "Say digits", passed: 3, decision: .pending),
            attempt("Too wordy", "Be brief", passed: 2, decision: .pending),
        ])
        try await store.decide(attemptID: ids[0], .accepted)
        try await store.decide(attemptID: ids[1], .rejected)
        let memory = try await store.memory(scope: .agent(agent), limit: 10)
        let spelled = try #require(memory.first { $0.hypothesis.rootCause.hasPrefix("Answers") })
        let wordy = try #require(memory.first { $0.hypothesis.rootCause == "Too wordy" })
        #expect(spelled.hypothesis.status == .confirmed)
        #expect(spelled.attempts.first?.decision == .accepted)
        #expect(wordy.hypothesis.status == .open)
        #expect(wordy.attempts.first?.decision == .rejected)
        // A decision is made once.
        await #expect(throws: (any Error).self) { try await store.decide(attemptID: ids[0], .rejected) }
    }

    @Test func oversizedOrEmptyTextIsRefused() async throws {
        let store = GRDBImprovementMemoryStore(database: try MinionsDatabase.inMemory())
        await #expect(throws: (any Error).self) { try await store.record([attempt(" ", "x", passed: 1)]) }
        await #expect(throws: (any Error).self) {
            try await store.record([attempt("c", String(repeating: "x", count: 5000), passed: 1)])
        }
        #expect(try await store.memory(scope: .agent(agent), limit: 10).isEmpty, "nothing half-written")
    }
}

// SE-002 (D-087): evidence rows, one per agent, problem kind and task; mining again updates the
// count instead of adding a row.
@Suite struct ImprovementEvidenceStoreTests {
    @Test func evidenceIsKeptOncePerTaskAndKindAndReadByScope() async throws {
        let store = GRDBImprovementMemoryStore(database: try MinionsDatabase.inMemory())
        let agent = UUID()
        let task = UUID()
        let first = ImprovementEvidence(
            scope: .agent(agent),
            kind: .toolNotGranted,
            taskID: task,
            count: 1,
            observedAt: Date(timeIntervalSince1970: 100)
        )
        #expect(try await store.addEvidence([first]) == 1)
        var again = first
        again.id = UUID()
        again.count = 3
        #expect(try await store.addEvidence([again]) == 0)
        _ = try await store.addEvidence([
            ImprovementEvidence(
                scope: .agent(agent),
                kind: .stepLimit,
                taskID: task,
                count: 1,
                observedAt: Date(timeIntervalSince1970: 200)
            ),
            ImprovementEvidence(
                scope: .agent(UUID()),
                kind: .stepLimit,
                taskID: UUID(),
                count: 1,
                observedAt: Date()
            ),
        ])
        let mine = try await store.evidence(scope: .agent(agent), limit: 10)
        #expect(mine.map(\.kind) == [.stepLimit, .toolNotGranted])
        #expect(mine.last?.count == 3 && mine.last?.id == first.id)
        #expect(try await store.evidence(scope: .agent(agent), limit: 1).count == 1)
    }

    // SE-004 (D-102)
    @Test func traceVerdictsAreSetReplacedAndCleared() async throws {
        let stores = try MinionsStores.inMemory()
        let a = UUID()
        let b = UUID()
        try await stores.memory.setTraceVerdict(taskID: a, .kept)
        try await stores.memory.setTraceVerdict(taskID: b, .kept)
        try await stores.memory.setTraceVerdict(taskID: b, .rejected)
        #expect(try await stores.memory.traceVerdicts() == [a: .kept, b: .rejected])
        try await stores.memory.setTraceVerdict(taskID: a, nil)
        #expect(try await stores.memory.traceVerdicts() == [b: .rejected])
    }
}
