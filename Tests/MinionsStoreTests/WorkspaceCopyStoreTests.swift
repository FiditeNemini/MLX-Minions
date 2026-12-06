import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Testing

// ST-002 (p4-apply, step 1): the store for each task's workspace copy.

@Suite struct WorkspaceCopyStoreTests {
    private func rig() async throws -> (EngineStores, TaskRecord) {
        let stores = try MinionsStores.inMemory()
        let agent = AgentProfile(name: "Scout", instructions: "")
        try await stores.agents.saveAgent(agent)
        let task = try await stores.lifecycle.create(NewTask(agentID: agent.id, request: "a"), by: .user)
        return (stores, task)
    }

    private func copy(_ taskID: UUID, _ baseline: [String: String]) -> WorkspaceCopy {
        // Device and inode above Int64.max: the bit pattern must round-trip.
        WorkspaceCopy(
            taskID: taskID,
            root: "/tmp/work",
            rootDevice: UInt64.max - 3,
            rootInode: 1 << 63,
            baseline: baseline,
            warnings: ["2 file(s) were not copied."]
        )
    }

    @Test func aCopyRoundTripsAndIsReplacedBySave() async throws {
        let (stores, task) = try await rig()
        #expect(try await stores.workspaceCopies.copy(taskID: task.id) == nil)

        var saved = copy(task.id, ["a.txt": "one\n", "src/b.py": "print('é')\n"])
        try await stores.workspaceCopies.save(saved)
        #expect(try await stores.workspaceCopies.copy(taskID: task.id) == saved)

        saved.harvest(["a.txt": "ONE\n", "new.txt": ""])
        saved.applied = ["a.txt"]
        try await stores.workspaceCopies.save(saved)
        let read = try #require(try await stores.workspaceCopies.copy(taskID: task.id))
        #expect(read == saved)
        #expect(read.review.files.map(\.path) == ["a.txt", "new.txt", "src/b.py"])
    }

    @Test func aCopyGoesWithItsTaskAndCanBeDeleted() async throws {
        let (stores, task) = try await rig()
        try await stores.workspaceCopies.save(copy(task.id, ["a.txt": "one\n"]))
        try await stores.workspaceCopies.delete(taskID: task.id)
        #expect(try await stores.workspaceCopies.copy(taskID: task.id) == nil)

        try await stores.workspaceCopies.save(copy(task.id, ["a.txt": "one\n"]))
        _ = try await stores.lifecycle.move(taskID: task.id, to: .cancelled, by: .user)
        try await stores.tasks.deleteTask(id: task.id)
        #expect(try await stores.workspaceCopies.copy(taskID: task.id) == nil)
    }

    @Test func aCopyForATaskThatDoesNotExistIsRefused() async throws {
        let (stores, _) = try await rig()
        let stray = UUID()
        await #expect(throws: TaskStoreError.taskNotFound(stray)) {
            try await stores.workspaceCopies.save(copy(stray, [:]))
        }
    }

    @Test func aCopyOverTheLimitsIsRefusedOnSave() async throws {
        let (stores, task) = try await rig()
        let store = stores.workspaceCopies
        func refused(_ change: (inout WorkspaceCopy) -> Void) async -> Bool {
            var bad = copy(task.id, ["a.txt": "one\n"])
            change(&bad)
            do {
                try await store.save(bad)
                return false
            } catch is WorkspaceChangeError {
                return true
            } catch {
                return false
            }
        }
        let big = String(repeating: "x", count: WorkspaceSnapshot.maxFileBytes + 1)
        #expect(await refused { $0.files["big.txt"] = big })
        #expect(await refused { $0.baseline["big.txt"] = big })
        #expect(await refused { $0.files[".env"] = "S=1" })
        #expect(await refused { $0.files["../out.txt"] = "x" })
        #expect(await refused { $0.files["node_modules/x.js"] = "x" })
        #expect(await refused { $0.files["nul.txt"] = "a\u{0}b" })
        #expect(await refused { $0.root = "relative" })
        #expect(
            await refused { copy in
                for index in 0...WorkspaceSnapshot.maxFiles { copy.files["f\(index).txt"] = "x" }
            }
        )
        #expect(
            await refused { copy in
                let chunk = String(repeating: "y", count: WorkspaceSnapshot.maxFileBytes)
                for index in 0..<9 { copy.files["c\(index).txt"] = chunk }
            }
        )
        #expect(await refused { $0.applied = ["../../etc/passwd"] })
        #expect(try await store.copy(taskID: task.id) == nil)
    }

    @Test func updateChangesTheStoredCopyInOneStep() async throws {
        let (stores, task) = try await rig()
        let store = stores.workspaceCopies
        #expect(try await store.update(taskID: task.id) { $0.applied.insert("a.txt") } == nil)

        let first = copy(task.id, ["a.txt": "one\n"])
        try await store.save(first)
        let updated = try await store.update(taskID: task.id) { $0.harvest(["a.txt": "two\n"]) }
        #expect(updated?.files == ["a.txt": "two\n"])
        #expect(updated?.revision != first.revision)
        #expect(try await store.copy(taskID: task.id) == updated)

        // A change that throws, or leaves an invalid copy, stores nothing.
        struct Stop: Error {}
        await #expect(throws: Stop.self) {
            try await store.update(taskID: task.id) { copy in
                copy.files = [:]
                throw Stop()
            }
        }
        await #expect(throws: WorkspaceChangeError.self) {
            try await store.update(taskID: task.id) { $0.files[".ssh/id"] = "k" }
        }
        #expect(try await store.copy(taskID: task.id) == updated)
    }
}
