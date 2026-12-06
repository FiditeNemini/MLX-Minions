import Foundation
import GRDB
import MinionsCore
import MinionsEngine
import Testing

@testable import MinionsStore

// p8-backup (OP-003): a consistent copy out; a checked restore in at the next launch, keeping
// what was there.
@Suite struct BackupTests {
    struct Folders {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("backup-\(UUID())")
        var data: URL { root.appendingPathComponent("data") }
        var backup: URL { root.appendingPathComponent("backup") }
        func clean() { try? FileManager.default.removeItem(at: root) }
    }

    func seed(_ data: URL) async throws -> EngineStores {
        let stores = try MinionsStores.open(directory: data)
        let agent = AgentProfile(name: "Scout", instructions: "x")
        try await stores.agents.saveAgent(agent)
        _ = try await stores.lifecycle.create(NewTask(agentID: agent.id, request: "hello"), by: .user)
        try FileManager.default.createDirectory(
            at: data.appendingPathComponent("Themes"),
            withIntermediateDirectories: true
        )
        try Data("{}".utf8).write(to: data.appendingPathComponent("Themes/mine.json"))
        return stores
    }

    @Test func aBackupHoldsTheDatabaseArtifactsThemesAndAManifest() async throws {
        let f = Folders()
        defer { f.clean() }
        _ = try await seed(f.data)
        let manifest = try Backup.write(dataDirectory: f.data, to: f.backup)
        #expect(manifest.agents == 1 && manifest.tasks == 1)
        #expect(
            FileManager.default.fileExists(atPath: f.backup.appendingPathComponent("minions.sqlite").path)
        )
        #expect(
            FileManager.default.fileExists(atPath: f.backup.appendingPathComponent("Themes/mine.json").path)
        )
        #expect(try Backup.check(f.backup) == manifest)
    }

    @Test func aRestoreIsAppliedAtLaunchAndKeepsTheOldData() async throws {
        let f = Folders()
        defer { f.clean() }
        _ = try await seed(f.data)
        _ = try Backup.write(dataDirectory: f.data, to: f.backup)
        // Something changes after the backup.
        let later = try MinionsStores.open(directory: f.data)
        try await later.agents.saveAgent(AgentProfile(name: "Atlas", instructions: "y"))

        try Backup.stageRestore(from: f.backup, dataDirectory: f.data)
        #expect(Backup.hasPendingRestore(dataDirectory: f.data))
        let kept = try #require(
            try Backup.applyPendingRestore(dataDirectory: f.data, stamp: "2026-11-22 1500")
        )
        #expect(kept.lastPathComponent == "data before restore 2026-11-22 1500")
        #expect(!Backup.hasPendingRestore(dataDirectory: f.data))
        let restored = try MinionsStores.open(directory: f.data)
        #expect(try await restored.agents.agents().map(\.name) == ["Scout"])
        let old = try MinionsStores.open(directory: kept)
        #expect(Set(try await old.agents.agents().map(\.name)) == ["Scout", "Atlas"])
    }

    @Test func nothingPendingMeansNothingHappens() throws {
        let f = Folders()
        defer { f.clean() }
        try FileManager.default.createDirectory(at: f.data, withIntermediateDirectories: true)
        #expect(try Backup.applyPendingRestore(dataDirectory: f.data, stamp: "x") == nil)
    }

    @Test func aBackupThatIsntOneIsRefused() throws {
        let f = Folders()
        defer { f.clean() }
        try FileManager.default.createDirectory(at: f.backup, withIntermediateDirectories: true)
        #expect(throws: Backup.Problem.self) { try Backup.check(f.backup) }
        try Data(#"{"format": 99}"#.utf8).write(to: f.backup.appendingPathComponent("backup.json"))
        #expect(throws: Backup.Problem.self) { try Backup.check(f.backup) }
    }

    // The app zips with `ditto -c -k --keepParent` and unzips with `ditto -x -k`: the manifest is
    // then one folder down, where the app looks for it.
    @Test func aZippedBackupUnzipsToACheckableFolder() async throws {
        let f = Folders()
        defer { f.clean() }
        _ = try await seed(f.data)
        let folder = f.root.appendingPathComponent("MLX-Minions Backup")
        let manifest = try Backup.write(dataDirectory: f.data, to: folder)
        let zip = f.root.appendingPathComponent("b.zip")
        func ditto(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            p.arguments = args
            try p.run()
            p.waitUntilExit()
            #expect(p.terminationStatus == 0)
        }
        try ditto(["-c", "-k", "--keepParent", folder.path, zip.path])
        let out = f.root.appendingPathComponent("out")
        try ditto(["-x", "-k", zip.path, out.path])
        #expect(try Backup.check(out.appendingPathComponent("MLX-Minions Backup")) == manifest)
    }

    @Test func aResetMovesTheDataAsideAtLaunchAndOnlyThen() async throws {
        let f = Folders()
        defer { f.clean() }
        _ = try await seed(f.data)
        #expect(try Backup.applyPendingReset(dataDirectory: f.data, trash: { _ in nil }) == nil)
        try Backup.stageReset(dataDirectory: f.data)
        #expect(Backup.hasPendingReset(dataDirectory: f.data))
        Backup.cancelReset(dataDirectory: f.data)
        #expect(!Backup.hasPendingReset(dataDirectory: f.data))
        try Backup.stageReset(dataDirectory: f.data)
        let aside = f.root.appendingPathComponent("trashed")
        let moved = try Backup.applyPendingReset(dataDirectory: f.data) { url in
            try FileManager.default.moveItem(at: url, to: aside)
            return aside
        }
        #expect(moved == aside)
        #expect(!FileManager.default.fileExists(atPath: f.data.path))
        #expect(!Backup.hasPendingReset(dataDirectory: f.data))
        let fresh = try MinionsStores.open(directory: f.data)
        #expect(try await fresh.agents.agents().isEmpty)
    }
}
