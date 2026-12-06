import Darwin
import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Synchronization
import Testing

// ST-002 (p4-apply, step 3): the engine's review and apply calls, their audit entries and the
// status event. Stub backend, real files in a temporary folder.

private final class ApplyRig: Sendable {
    let engine: MinionsEngine
    let folder: URL
    let task: TaskRecord
    let trashed = Mutex<[String]>([])

    init(engine: MinionsEngine, folder: URL, task: TaskRecord) {
        self.engine = engine
        self.folder = folder
        self.task = task
    }

    var stores: EngineStores { engine.stores }

    /// A completed task whose sandbox changed a.txt, deleted gone.txt and added new/c.txt.
    static func make(finished: Bool = true) async throws -> ApplyRig {
        let made = FileManager.default.temporaryDirectory
            .appendingPathComponent("minions-engine-apply-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        let folder = URL(fileURLWithPath: try #require(realpath(made.path, nil).map { String(cString: $0) }))
        for (name, text) in ["a.txt": "one\n", "gone.txt": "bye\n", "same.txt": "s\n"] {
            try Data(text.utf8).write(to: folder.appendingPathComponent(name))
        }
        let engine = MinionsEngine(backend: StubBackend(), stores: try MinionsStores.inMemory())
        let agent = AgentProfile(name: "Scout", instructions: "", allowedCapabilities: [.sandbox])
        try await engine.stores.agents.saveAgent(agent)
        let task = try await engine.stores.lifecycle.create(
            NewTask(agentID: agent.id, request: "edit", grants: [.sandbox], workspace: folder),
            by: .user
        )
        _ = try await engine.stores.lifecycle.move(taskID: task.id, to: .running, by: .system)
        let sessions = engine.makeSandboxSessions()
        let sandbox = try await sessions.open(taskID: task.id, workspace: folder).sandbox
        try await sandbox.writeFile(try SandboxPath("a.txt"), contents: Data("ONE\n".utf8))
        try await sandbox.writeFile(try SandboxPath("new/c.txt"), contents: Data("three\n".utf8))
        let stub = try #require(engine.backend.sandbox as? StubSandboxRuntime)
        await stub.removeFile(try SandboxPath("gone.txt"), taskID: task.id)
        await sessions.close(taskID: task.id)
        if finished {
            _ = try await engine.stores.lifecycle.move(taskID: task.id, to: .completed, by: .system)
        }
        return ApplyRig(engine: engine, folder: folder, task: task)
    }

    func read(_ path: String) -> String? {
        try? String(contentsOf: folder.appendingPathComponent(path), encoding: .utf8)
    }

    func write(_ path: String, _ text: String) throws {
        try Data(text.utf8).write(to: folder.appendingPathComponent(path))
    }

    /// Deletions land in a list instead of the real Trash; `failing` makes the Trash refuse.
    func applier(failing: Bool = false) -> WorkspaceApplier {
        WorkspaceApplier { [self] url in
            struct Refused: Error {}
            if failing { throw Refused() }
            trashed.withLock { $0.append(url.lastPathComponent) }
            try FileManager.default.removeItem(at: url)
        }
    }

    func apply(_ paths: [String], revision: UUID? = nil, failingTrash: Bool = false) async throws
        -> ApplyReport
    {
        let current = try await engine.changes(taskID: task.id).revision
        return try await engine.applyChanges(
            taskID: task.id,
            revision: revision ?? current,
            paths: paths,
            applier: applier(failing: failingTrash)
        )
    }

    func auditEntries() async throws -> [AuditEntry] {
        try await stores.audit.entries(
            matching: AuditFilter(taskID: task.id, action: .changesApplied),
            before: nil,
            limit: 100
        ).reversed()
    }

    func cleanUp() { try? FileManager.default.removeItem(at: folder) }
}

@Suite struct ReviewedApplyTests {
    @Test func onlyTheNamedFilesReachTheFolderAndTheApplyIsRecorded() async throws {
        let rig = try await ApplyRig.make()
        defer { rig.cleanUp() }
        let review = try await rig.engine.changes(taskID: rig.task.id)
        #expect(review.files.map(\.path) == ["a.txt", "gone.txt", "new/c.txt"])
        #expect(review.files.allSatisfy { !$0.applied })
        // Reviewing changes nothing.
        #expect(rig.read("a.txt") == "one\n" && rig.read("new/c.txt") == nil)

        let report = try await rig.apply(["new/c.txt", "gone.txt"])
        #expect(report.applied == ["new/c.txt", "gone.txt"])
        #expect(report.failure == nil && report.notApplied.isEmpty)
        #expect(rig.read("new/c.txt") == "three\n" && rig.read("gone.txt") == nil)
        #expect(rig.trashed.withLock { $0 } == ["gone.txt"])
        // The file nobody named is as the user has it.
        #expect(rig.read("a.txt") == "one\n")
        #expect(report.review.files.map(\.applied) == [false, true, true])
        #expect(report.review.revision == review.revision)
        #expect(try await rig.engine.changes(taskID: rig.task.id) == report.review)

        // Audited as started and finished, with counts only.
        let entries = try await rig.auditEntries()
        #expect(entries.map(\.outcome) == [.ok, .ok])
        #expect(entries.allSatisfy { $0.actor == .user })
        #expect(entries[0].detail.values == ["files": .int(2), "phase": .string("started")])
        #expect(
            entries[1].detail.values == ["files": .int(2), "applied": .int(2), "phase": .string("finished")]
        )
        #expect(entries[1].parentSequence == entries[0].sequence)
        #expect(try await rig.stores.audit.verify().isIntact)
        let events = try await rig.stores.status.events(after: 0, limit: 100)
        #expect(events.filter { $0.event == .applied && $0.taskID == rig.task.id }.count == 1)

        // A second apply of the same file is refused; the rest can still be applied.
        await #expect(throws: WorkspaceChangeError.noChange("gone.txt")) { try await rig.apply(["gone.txt"]) }
        #expect(try await rig.apply(["a.txt"]).applied == ["a.txt"])
        #expect(rig.read("a.txt") == "ONE\n")
    }

    @Test func aSelectionWithAnythingWrongIsRefusedWhole() async throws {
        let rig = try await ApplyRig.make()
        defer { rig.cleanUp() }
        let cases: [([String], UUID?, WorkspaceChangeError)] = [
            (["a.txt"], UUID(), .staleReview),
            ([], nil, .badSelection("between 1 and 500 files")),
            (["a.txt", "a.txt"], nil, .badSelection("a file is listed twice")),
            (["a.txt", "same.txt"], nil, .noChange("same.txt")),
            (["a.txt", "missing.txt"], nil, .noChange("missing.txt")),
            (["a.txt", "../outside.txt"], nil, .noChange("../outside.txt")),
            (["a.txt", ".env"], nil, .noChange(".env")),
        ]
        for (paths, revision, expected) in cases {
            await #expect(throws: expected) { try await rig.apply(paths, revision: revision) }
        }
        #expect(rig.read("a.txt") == "one\n" && rig.read("gone.txt") == "bye\n")
        #expect(try await rig.engine.changes(taskID: rig.task.id).files.allSatisfy { !$0.applied })

        // Each refusal is audited as denied with a fixed label: no path, no text.
        let entries = try await rig.auditEntries()
        #expect(entries.count == cases.count && entries.allSatisfy { $0.outcome == .denied })
        #expect(
            entries.map { $0.detail.values["reason"] } == [
                .string("stale_review"), .string("bad_selection"), .string("bad_selection"),
                .string("no_change"), .string("no_change"), .string("no_change"), .string("no_change"),
            ]
        )
        #expect(try await rig.stores.status.events(after: 0, limit: 100).allSatisfy { $0.event != .applied })
        #expect(try await rig.stores.audit.verify().isIntact)
    }

    @Test func aFileTheUserChangedIsAConflictAndStaysAsTheyWroteIt() async throws {
        let rig = try await ApplyRig.make()
        defer { rig.cleanUp() }
        try rig.write("a.txt", "the user's own edit\n")
        await #expect(throws: WorkspaceChangeError.conflict("a.txt")) {
            try await rig.apply(["new/c.txt", "a.txt", "gone.txt"])
        }
        // Nothing of the selection was written, the user's file least of all.
        #expect(rig.read("a.txt") == "the user's own edit\n")
        #expect(rig.read("new/c.txt") == nil && rig.read("gone.txt") == "bye\n")
        let entries = try await rig.auditEntries()
        #expect(entries.map(\.outcome) == [.denied])
        #expect(entries[0].detail.values == ["files": .int(3), "reason": .string("conflict")])
        let text = String(describing: entries[0].detail.values)
        #expect(!text.contains("a.txt") && !text.contains("user"))

        // The files without a conflict still apply.
        #expect(try await rig.apply(["new/c.txt", "gone.txt"]).applied == ["new/c.txt", "gone.txt"])
        #expect(rig.read("a.txt") == "the user's own edit\n")
    }

    @Test func aFailurePartWayStopsThereAndKeepsWhatWasApplied() async throws {
        let rig = try await ApplyRig.make()
        defer { rig.cleanUp() }
        let report = try await rig.apply(["a.txt", "gone.txt", "new/c.txt"], failingTrash: true)
        #expect(report.applied == ["a.txt"])
        #expect(
            report.failure == .failed(path: "gone.txt", reason: "it could not be moved to the Trash")
        )
        #expect(report.notApplied == ["gone.txt", "new/c.txt"])
        #expect(
            rig.read("a.txt") == "ONE\n" && rig.read("gone.txt") == "bye\n" && rig.read("new/c.txt") == nil
        )
        #expect(report.review.files.map(\.applied) == [true, false, false])

        let entries = try await rig.auditEntries()
        #expect(entries.map(\.outcome) == [.ok, .error])
        #expect(
            entries[1].detail.values == [
                "files": .int(3), "applied": .int(1), "phase": .string("finished"),
                "reason": .string("failed"),
            ]
        )
        #expect(
            try await rig.stores.status.events(after: 0, limit: 100).filter { $0.event == .applied }.count
                == 1
        )
    }

    @Test func aTaskThatHasNotStoppedOrHasNoCopyHasNothingToApply() async throws {
        let running = try await ApplyRig.make(finished: false)
        defer { running.cleanUp() }
        await #expect(throws: WorkspaceChangeError.taskNotStopped(.running)) {
            try await running.engine.changes(taskID: running.task.id)
        }
        await #expect(throws: WorkspaceChangeError.taskNotStopped(.running)) {
            try await running.engine.applyChanges(taskID: running.task.id, revision: UUID(), paths: ["a.txt"])
        }
        #expect(running.read("a.txt") == "one\n")
        #expect(try await running.auditEntries().map(\.outcome) == [.denied])

        // Waiting on the user counts as stopped: its copy was saved before it went waiting.
        _ = try await running.stores.lifecycle.move(taskID: running.task.id, to: .waiting, by: .system)
        #expect(try await running.engine.changes(taskID: running.task.id).files.count == 3)

        let engine = running.engine
        let agent = try #require(try await engine.stores.agents.agents().first)
        let plain = try await engine.stores.lifecycle.create(
            NewTask(agentID: agent.id, request: "x"),
            by: .user
        )
        _ = try await engine.stores.lifecycle.move(taskID: plain.id, to: .cancelled, by: .user)
        await #expect(throws: WorkspaceChangeError.nothingToReview) {
            try await engine.changes(taskID: plain.id)
        }
        let stray = UUID()
        await #expect(throws: TaskStoreError.taskNotFound(stray)) { try await engine.changes(taskID: stray) }
    }

    @Test func aHarvestThatLandsDuringAnApplyIsNotUndone() async throws {
        let rig = try await ApplyRig.make()
        defer { rig.cleanUp() }
        let review = try await rig.engine.changes(taskID: rig.task.id)
        // The Trash step stands in for "meanwhile": the stored copy moves on while the apply runs.
        let stores = rig.stores
        let taskID = rig.task.id
        let applier = WorkspaceApplier { url in
            try FileManager.default.removeItem(at: url)
            let moved = Task {
                try await stores.workspaceCopies.update(taskID: taskID) { copy in
                    copy.harvest(["a.txt": "LATER\n", "same.txt": "s\n", "new/c.txt": "three\n"])
                }
            }
            // The applier is synchronous: wait for the store on a semaphore.
            let done = DispatchSemaphore(value: 0)
            Task {
                _ = try? await moved.value
                done.signal()
            }
            done.wait()
        }
        let report = try await rig.engine.applyChanges(
            taskID: taskID,
            revision: review.revision,
            paths: ["gone.txt", "a.txt"],
            applier: applier
        )
        #expect(report.applied == ["gone.txt"] && report.failure == .staleReview)
        #expect(report.notApplied == ["a.txt"])
        // The newer harvest is what the store holds, with the applied deletion marked.
        #expect(report.review.revision != review.revision)
        #expect(report.review.files.first { $0.path == "a.txt" }?.after == "LATER\n")
        #expect(report.review.files.first { $0.path == "gone.txt" }?.applied == true)
        #expect(rig.read("a.txt") == "one\n")
    }
}
