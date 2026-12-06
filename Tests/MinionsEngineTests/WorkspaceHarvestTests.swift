import Darwin
import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Testing

// ST-002 (p4-apply, step 2): the copy is captured when a sandbox is seeded, brought up to date
// before the task is seen to stop, restored when the task goes on elsewhere, and a follow-up
// starts from the folder plus the earlier task's unapplied changes. Stub runtime throughout.

private final class Folder: Sendable {
    let url: URL

    init(_ files: [String: String]) throws {
        let made = FileManager.default.temporaryDirectory
            .appendingPathComponent("minions-harvest-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        url = URL(fileURLWithPath: try #require(realpath(made.path, nil).map { String(cString: $0) }))
        for (path, text) in files { try write(path, text) }
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func write(_ path: String, _ text: String) throws {
        let file = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: file)
    }

    func read(_ path: String) -> String? {
        try? String(contentsOf: url.appendingPathComponent(path), encoding: .utf8)
    }
}

private struct HarvestRig {
    let stores: EngineStores
    let agent: AgentProfile
    let runtime: StubSandboxRuntime
    let sessions: SandboxSessions

    static func make() async throws -> HarvestRig {
        let stores = try MinionsStores.inMemory()
        let agent = AgentProfile(name: "Scout", instructions: "", allowedCapabilities: [.sandbox])
        try await stores.agents.saveAgent(agent)
        let runtime = StubSandboxRuntime()
        return HarvestRig(stores: stores, agent: agent, runtime: runtime, sessions: sessions(stores, runtime))
    }

    static func sessions(_ stores: EngineStores, _ runtime: StubSandboxRuntime) -> SandboxSessions {
        SandboxSessions(runtime: runtime, copies: stores.workspaceCopies, tasks: stores.tasks)
    }

    func task(_ folder: Folder?, continues: UUID? = nil) async throws -> TaskRecord {
        try await stores.lifecycle.create(
            NewTask(
                agentID: agent.id,
                request: "do it",
                grants: [.sandbox],
                workspace: folder?.url,
                continuesTaskID: continues
            ),
            by: .user
        )
    }

    func open(_ task: TaskRecord, in sessions: SandboxSessions? = nil) async throws -> SandboxSessions.Opened
    {
        try await (sessions ?? self.sessions).open(taskID: task.id, workspace: task.workspace)
    }

    func write(_ task: TaskRecord, _ path: String, _ text: String) async throws {
        try await open(task).sandbox.writeFile(try SandboxPath(path), contents: Data(text.utf8))
    }

    func sandboxFile(_ task: TaskRecord, _ path: String, in sessions: SandboxSessions? = nil) async throws
        -> String?
    {
        let sandbox = try await open(task, in: sessions).sandbox
        guard let data = try? await sandbox.readFile(try SandboxPath(path), maxBytes: nil) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func copy(_ task: TaskRecord) async throws -> WorkspaceCopy? {
        try await stores.workspaceCopies.copy(taskID: task.id)
    }

    func finish(_ task: TaskRecord) async throws {
        await sessions.close(taskID: task.id)
        _ = try await stores.lifecycle.move(taskID: task.id, to: .running, by: .system)
        _ = try await stores.lifecycle.move(taskID: task.id, to: .completed, by: .system)
    }
}

@Suite struct WorkspaceHarvestTests {
    @Test func theCopyIsTakenAtTheFirstUseAndHoldsExactlyWhatTheTaskChanged() async throws {
        let folder = try Folder([
            "a.txt": "one\n", "b.txt": "two\n", "keep.txt": "same\n", ".env": "S=1\n",
            "__pycache__/m.py": "cached\n",
        ])
        let rig = try await HarvestRig.make()
        let task = try await rig.task(folder)
        #expect(try await rig.copy(task) == nil)

        let opened = try await rig.open(task)
        // `__pycache__` is read by the snapshot but is never part of a copy: counted as left out.
        #expect(opened.started?.workspace == .copied(files: 3, skipped: 1, truncated: false))
        let taken = try #require(try await rig.copy(task))
        #expect(taken.baseline == ["a.txt": "one\n", "b.txt": "two\n", "keep.txt": "same\n"])
        #expect(taken.root == folder.url.path && taken.review.files.isEmpty)
        #expect(try await rig.sandboxFile(task, "__pycache__/m.py") == nil)

        try await rig.write(task, "a.txt", "ONE\n")
        try await rig.write(task, "new/c.txt", "three\n")
        try await rig.write(task, ".cache/x", "hidden\n")
        try await rig.write(
            task,
            "big.txt",
            String(repeating: "x", count: WorkspaceSnapshot.maxFileBytes + 1)
        )
        await rig.runtime.removeFile(try SandboxPath("b.txt"), taskID: task.id)

        await rig.sessions.close(taskID: task.id)
        let left = try #require(try await rig.copy(task))
        #expect(
            left.review.files == [
                ChangeFile(path: "a.txt", before: "one\n", after: "ONE\n"),
                ChangeFile(path: "b.txt", before: "two\n", after: nil),
                ChangeFile(path: "new/c.txt", before: nil, after: "three\n"),
            ]
        )
        #expect(
            left.warnings.contains { $0.hasPrefix("2 file(s) in the sandbox are not part of the changes") }
        )
        #expect(left.revision != taken.revision)
        #expect(await rig.runtime.liveTaskIDs.isEmpty)
        // Nothing reached the folder.
        #expect(folder.read("a.txt") == "one\n" && folder.read("b.txt") == "two\n")
        #expect(folder.read("new/c.txt") == nil)
    }

    @Test func aFileStillInTheSandboxIsNeverShownAsDeleted() async throws {
        let folder = try Folder(["a.txt": "one\n", "b.txt": "two\n", "c.txt": "three\n"])
        let rig = try await HarvestRig.make()
        let task = try await rig.task(folder)
        _ = try await rig.open(task)
        // Grown past the per-file limit, and turned into bytes that are not text.
        try await rig.write(task, "a.txt", String(repeating: "x", count: WorkspaceSnapshot.maxFileBytes + 1))
        try await rig.open(task).sandbox.writeFile(
            try SandboxPath("b.txt"),
            contents: Data([0xFF, 0xFE, 0x00])
        )
        try await rig.write(task, "c.txt", "THREE\n")
        await rig.sessions.harvest(taskID: task.id)

        let left = try #require(try await rig.copy(task))
        #expect(left.review.files == [ChangeFile(path: "c.txt", before: "three\n", after: "THREE\n")])
        #expect(left.warnings.contains { $0.hasPrefix("2 file(s) could not be read back") })

        // A sandbox that cannot be listed leaves the copy as it was, and the next try reads it.
        try await rig.write(task, "c.txt", "again\n")
        await rig.runtime.failListings(1)
        await rig.sessions.harvest(taskID: task.id)
        #expect(try await rig.copy(task) == left)
        await rig.sessions.harvest(taskID: task.id)
        #expect(try await rig.copy(task)?.files["c.txt"] == "again\n")
    }

    @Test func harvestRulesHoldForACutListingAndForTooMuch() throws {
        let base = WorkspaceCopy(
            taskID: UUID(),
            root: "/w",
            rootDevice: 1,
            rootInode: 2,
            baseline: ["a.txt": "one\n", "b.txt": "two\n"]
        )
        // The listing was cut: what was not seen is kept, what was seen is taken.
        var cut = base
        cut.harvest(SandboxHarvest(files: ["a.txt": "ONE\n"], complete: false))
        #expect(cut.files == ["a.txt": "ONE\n", "b.txt": "two\n"])

        // More than a copy can hold: nothing is taken and the review says so.
        var many = base
        var files = ["a.txt": "ONE\n"]
        for index in 0..<WorkspaceSnapshot.maxFiles { files["f\(index).txt"] = "x" }
        many.harvest(files)
        #expect(many.files == base.files && many.revision == base.revision)
        #expect(many.warnings == [WorkspaceCopy.overflowNote])
        var heavy = base
        heavy.harvest(SandboxHarvest(overflow: true))
        #expect(heavy.files == base.files && heavy.warnings == [WorkspaceCopy.overflowNote])
        // Once it fits again the warning goes.
        many.harvest(["a.txt": "ONE\n"])
        #expect(many.warnings.isEmpty && many.review.files.map(\.path) == ["a.txt", "b.txt"])
        try many.validate()
    }

    @Test func harvestHappensOnceUntilTheSandboxIsUsedAgain() async throws {
        let folder = try Folder(["a.txt": "one\n"])
        let rig = try await HarvestRig.make()
        let task = try await rig.task(folder)
        try await rig.write(task, "a.txt", "two\n")
        await rig.sessions.harvest(taskID: task.id)
        let first = try #require(try await rig.copy(task))
        #expect(first.files == ["a.txt": "two\n"])
        // The sandbox is still there (a waiting task keeps it).
        #expect(await rig.runtime.liveTaskIDs == [task.id])

        // Not used since: a listing failure now would show, and does not.
        await rig.runtime.failListings(1)
        await rig.sessions.close(taskID: task.id)
        #expect(try await rig.copy(task) == first)
    }

    @Test func aTaskWithoutAWorkspaceHasNoCopy() async throws {
        let rig = try await HarvestRig.make()
        let task = try await rig.task(nil)
        #expect(try await rig.open(task).started?.workspace == SandboxSessions.Start.Workspace.none)
        try await rig.write(task, "a.txt", "one\n")
        await rig.sessions.close(taskID: task.id)
        #expect(try await rig.copy(task) == nil)
    }

    @Test func aTaskThatGoesOnInANewProcessGetsItsOwnFilesBack() async throws {
        let folder = try Folder(["a.txt": "one\n", "b.txt": "two\n"])
        let rig = try await HarvestRig.make()
        let task = try await rig.task(folder)
        try await rig.write(task, "a.txt", "mine\n")
        try await rig.write(task, "notes.md", "n\n")
        await rig.sessions.harvest(taskID: task.id)  // as the loop does when the task waits
        let saved = try #require(try await rig.copy(task))

        // The user edits the folder meanwhile; a new process has no sandbox for the task.
        try folder.write("b.txt", "user\n")
        let later = HarvestRig.sessions(rig.stores, StubSandboxRuntime())
        let opened = try await rig.open(task, in: later)
        #expect(opened.started?.workspace == .restored(files: 3))
        #expect(opened.started?.notice.contains("restored from this task's saved copy") == true)
        #expect(try await rig.sandboxFile(task, "a.txt", in: later) == "mine\n")
        #expect(try await rig.sandboxFile(task, "notes.md", in: later) == "n\n")
        #expect(try await rig.sandboxFile(task, "b.txt", in: later) == "two\n")
        await later.close(taskID: task.id)
        // Same baseline, same changes: the review did not move.
        #expect(try await rig.copy(task) == saved)
    }

    @Test func aFollowUpStartsFromTheFolderPlusTheEarlierUnappliedChanges() async throws {
        let folder = try Folder([
            "a.txt": "a0\n", "b.txt": "b0\n", "c.txt": "c0\n", "d.txt": "d0\n", "e.txt": "e0\n",
        ])
        let rig = try await HarvestRig.make()
        let first = try await rig.task(folder)
        try await rig.write(first, "a.txt", "a1\n")  // stays unapplied
        try await rig.write(first, "b.txt", "b1\n")  // the user applies it
        try await rig.write(first, "d.txt", "d1\n")  // the user edits d.txt differently
        try await rig.write(first, "new.txt", "n1\n")  // unapplied addition
        await rig.runtime.removeFile(try SandboxPath("e.txt"), taskID: first.id)  // unapplied deletion
        try await rig.finish(first)

        var applied = try #require(try await rig.copy(first))
        try WorkspaceApplier().applyOne(&applied, path: "b.txt")
        try await rig.stores.workspaceCopies.save(applied)
        try folder.write("c.txt", "c-user\n")
        try folder.write("d.txt", "d-user\n")

        // A follow-up that never uses its sandbox has no copy; the one after it still finds the first.
        let idle = try await rig.task(folder, continues: first.id)
        try await rig.finish(idle)
        #expect(try await rig.copy(idle) == nil)
        let second = try await rig.task(folder, continues: idle.id)

        let opened = try await rig.open(second)
        #expect(opened.started?.workspace == .copied(files: 5, skipped: 0, truncated: false))
        #expect(opened.started?.carried == 3 && opened.started?.notCarried == 1)
        #expect(opened.started?.notice.contains("3 file changes from the earlier task are included") == true)
        #expect(try await rig.sandboxFile(second, "a.txt") == "a1\n")
        #expect(try await rig.sandboxFile(second, "b.txt") == "b1\n")
        #expect(try await rig.sandboxFile(second, "c.txt") == "c-user\n")
        #expect(try await rig.sandboxFile(second, "d.txt") == "d-user\n")
        #expect(try await rig.sandboxFile(second, "new.txt") == "n1\n")
        #expect(try await rig.sandboxFile(second, "e.txt") == nil)

        try await rig.write(second, "c.txt", "c2\n")
        await rig.sessions.close(taskID: second.id)
        var copy = try #require(try await rig.copy(second))
        // Reviewed against the folder as it is now: the applied file is not a change any more.
        #expect(
            copy.review.files == [
                ChangeFile(path: "a.txt", before: "a0\n", after: "a1\n"),
                ChangeFile(path: "c.txt", before: "c-user\n", after: "c2\n"),
                ChangeFile(path: "e.txt", before: "e0\n", after: nil),
                ChangeFile(path: "new.txt", before: nil, after: "n1\n"),
            ]
        )
        #expect(copy.warnings.contains { $0.hasPrefix("1 change(s) from the earlier task were not carried") })
        // And they apply without a conflict.
        let applier = WorkspaceApplier { try FileManager.default.removeItem(at: $0) }
        try applier.preflight(copy, revision: copy.revision, paths: ["a.txt", "c.txt", "e.txt", "new.txt"])
        for path in ["a.txt", "c.txt", "e.txt", "new.txt"] { try applier.applyOne(&copy, path: path) }
        #expect(folder.read("a.txt") == "a1\n" && folder.read("c.txt") == "c2\n")
        #expect(folder.read("e.txt") == nil && folder.read("new.txt") == "n1\n")
        #expect(folder.read("d.txt") == "d-user\n")
        // The earlier task's own record is untouched.
        #expect(try await rig.copy(first) == applied)
    }

    @Test func carryLeavesOutWhatNoLongerFitsTheFolder() throws {
        func copy(_ baseline: [String: String], _ files: [String: String]? = nil) -> WorkspaceCopy {
            WorkspaceCopy(
                taskID: UUID(),
                root: "/w",
                rootDevice: 1,
                rootInode: 2,
                baseline: baseline,
                files: files
            )
        }
        let earlier = copy(
            ["a.txt": "a0", "dir": "was a file"],
            ["a.txt": "a1", "dir": "was a file", "lib/x.txt": "x", "same.txt": "s"]
        )
        // `lib` is a file in the folder now, and same.txt already holds the earlier text.
        var now = copy(["a.txt": "a0", "lib": "file", "same.txt": "s"])
        let result = now.carry(from: earlier)
        #expect(result.carried == 1 && result.notCarried == 1)
        #expect(now.files == ["a.txt": "a1", "lib": "file", "same.txt": "s"])
        try now.validate()

        // Another folder: nothing is carried.
        var elsewhere = WorkspaceCopy(
            taskID: UUID(),
            root: "/other",
            rootDevice: 1,
            rootInode: 2,
            baseline: [:]
        )
        #expect(elsewhere.carry(from: earlier) == (0, 0))
        #expect(elsewhere.files.isEmpty && elsewhere.warnings.isEmpty)
    }
}

/// Writes a file, then asks the user; after the answer writes another and finishes.
private final class EditThenAsk: ChatModel {
    let modelName = "edit-then-ask"
    func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        let results = request.messages.filter { $0.role == .tool }.count
        func call(_ name: String, _ arguments: String) -> GenerationEvent {
            .toolCall(ToolCall(id: "", name: name, argumentsJSON: arguments))
        }
        let event: GenerationEvent =
            switch results {
            case 0: call("write_file", #"{"path":"a.txt","content":"first\n"}"#)
            case 1: call("ask_user", #"{"question":"Go on?"}"#)
            case 2: call("write_file", #"{"path":"b.txt","content":"second\n"}"#)
            default: .text("Done.")
            }
        return AsyncThrowingStream { continuation in
            continuation.yield(event)
            continuation.yield(
                .finished(GenerationStats(promptTokens: 1, completionTokens: 1, decodeSeconds: 0.1))
            )
            continuation.finish()
        }
    }
}

@Suite struct LoopHarvestTests {
    @Test func theChangesAreSavedBeforeTheTaskWaitsAndBeforeItCompletes() async throws {
        let folder = try Folder(["a.txt": "one\n"])
        let rig = try await HarvestRig.make()
        let loop = AgentLoop(
            stores: rig.stores,
            model: EditThenAsk(),
            tools: ToolRegistry(SandboxTools.all(sessions: rig.sessions) + [AskUserTool()]),
            sandboxes: rig.sessions
        )
        let task = try await rig.task(folder)

        #expect(try await loop.run(taskID: task.id).state == .waiting)
        let waiting = try #require(try await rig.copy(task))
        #expect(waiting.review.files.map(\.path) == ["a.txt"])
        #expect(await rig.runtime.liveTaskIDs == [task.id])

        try await loop.answer(taskID: task.id, text: "yes")
        #expect(try await loop.run(taskID: task.id).state == .completed)
        let done = try #require(try await rig.copy(task))
        #expect(done.review.files.map(\.path) == ["a.txt", "b.txt"])
        #expect(done.revision != waiting.revision)
        #expect(await rig.runtime.liveTaskIDs.isEmpty)
        #expect(folder.read("a.txt") == "one\n" && folder.read("b.txt") == nil)
    }

    @Test func aCancelledRunStillSavesWhatItChanged() async throws {
        let folder = try Folder(["a.txt": "one\n"])
        let rig = try await HarvestRig.make()
        let loop = AgentLoop(
            stores: rig.stores,
            model: EditThenAsk(),
            tools: ToolRegistry(SandboxTools.all(sessions: rig.sessions) + [AskUserTool()]),
            sandboxes: rig.sessions
        )
        let queue = TaskQueue(loop: loop)
        let task = try await rig.task(folder)
        await queue.start()
        #expect(try await eventually { try await rig.stores.tasks.task(id: task.id)?.state == .waiting })
        try await queue.cancel(taskID: task.id)
        #expect(try await rig.stores.tasks.task(id: task.id)?.state == .cancelled)
        #expect(try await rig.copy(task)?.review.files.map(\.path) == ["a.txt"])
        #expect(await rig.runtime.liveTaskIDs.isEmpty)
        await queue.stop()
    }
}
