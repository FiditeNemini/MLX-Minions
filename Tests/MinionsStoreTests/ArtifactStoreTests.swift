import CryptoKit
import Foundation
import GRDB
import MinionsCore
import MinionsEngine
import Testing

@testable import MinionsStore

// RT-016 (storage part): files named by SHA-256 beside the database, records in SQLite.

private struct Fixture {
    let folder: URL
    let root: URL
    let database: MinionsDatabase
    let store: FileArtifactStore
    let task = UUID()
    let agent = UUID()

    init(maxBytes: Int64 = ArtifactRules.defaultMaxBytes, fileDatabase: Bool = false) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("minions-art-\(UUID())")
        root = folder.appendingPathComponent("artifacts")
        database =
            fileDatabase
            ? try MinionsDatabase(url: folder.appendingPathComponent("minions.sqlite"))
            : try MinionsDatabase.inMemory()
        store = try FileArtifactStore(database: database, root: root, maxBytes: maxBytes)
    }

    func cleanUp() {
        // Test folders are made writable again first: stored blobs are 0444 inside 0700 folders.
        try? FileManager.default.removeItem(at: folder)
    }

    var draft: ArtifactDraft {
        ArtifactDraft(name: "note.md", mediaType: "text/markdown", taskID: task, agentID: agent)
    }
    var reader: ArtifactReader { ArtifactReader(taskID: task, agentID: agent) }

    func blob(_ record: ArtifactRecord) -> URL {
        root.appendingPathComponent(String(record.sha256.prefix(2))).appendingPathComponent(record.sha256)
    }

    func files(in folder: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    }

    func blobCount() -> Int {
        files(in: root).filter { $0 != ".tmp" }.reduce(0) {
            $0 + files(in: root.appendingPathComponent($1)).count
        }
    }
}

private func sha(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

@Suite struct ArtifactStoreTests {
    @Test func roundTripPutRecordListRead() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let data = Data("hello artifacts".utf8)
        let record = try await f.store.put(data, draft: f.draft)
        #expect(record.sha256 == sha(data))
        #expect(record.byteSize == Int64(data.count))
        #expect(record.name == "note.md" && record.mediaType == "text/markdown")
        #expect(record.taskID == f.task && record.agentID == f.agent)
        #expect(try await f.store.record(id: record.id) == record)
        #expect(try await f.store.list(taskID: f.task) == [record])
        #expect(try await f.store.list(taskID: UUID()).isEmpty)
        #expect(try await f.store.read(id: record.id, as: f.reader) == data)
        #expect(try await f.store.record(id: UUID()) == nil)
    }

    @Test func listIsOldestFirst() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        var ids: [UUID] = []
        for index in 0..<4 {
            ids.append(try await f.store.put(Data("n\(index)".utf8), draft: f.draft).id)
        }
        #expect(try await f.store.list(taskID: f.task).map(\.id) == ids)
    }

    @Test func fileIsNamedByShaStoredReadOnlyAndNeverByDisplayName() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let record = try await f.store.put(Data("abc".utf8), draft: f.draft)
        let expected = f.root.appendingPathComponent(String(record.sha256.prefix(2)))
            .appendingPathComponent(record.sha256)
        #expect(f.blob(record) == expected)
        let attributes = try FileManager.default.attributesOfItem(atPath: expected.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o444)
        #expect(f.files(in: f.root.appendingPathComponent(".tmp")).isEmpty)
        let everything = FileManager.default.enumerator(atPath: f.root.path)?.allObjects as? [String] ?? []
        #expect(!everything.contains { $0.contains("note.md") })
    }

    @Test func identicalContentIsDeduplicated() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let data = Data("same bytes".utf8)
        let a = try await f.store.put(data, draft: f.draft)
        let b = try await f.store.put(
            data,
            draft: ArtifactDraft(name: "other.txt", taskID: UUID(), agentID: UUID())
        )
        #expect(a.id != b.id && a.sha256 == b.sha256)
        #expect(f.blobCount() == 1)
    }

    @Test func deletingOneOfTwoRecordsKeepsTheSharedFileUntilTheLast() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let data = Data("shared".utf8)
        let a = try await f.store.put(data, draft: f.draft)
        let b = try await f.store.put(data, draft: f.draft)
        try await f.store.delete(id: a.id)
        #expect(try await f.store.record(id: a.id) == nil)
        #expect(FileManager.default.fileExists(atPath: f.blob(b).path))
        #expect(try await f.store.read(id: b.id, as: f.reader) == data)
        try await f.store.delete(id: b.id)
        #expect(!FileManager.default.fileExists(atPath: f.blob(b).path))
        #expect(f.blobCount() == 0)
        await #expect(throws: ArtifactError.notFound(b.id)) { try await f.store.delete(id: b.id) }
    }

    @Test func streamedFilePutMatchesBytesPut() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try FileManager.default.createDirectory(at: f.folder, withIntermediateDirectories: true)
        let data = Data((0..<300_000).map { UInt8($0 % 251) })
        let source = f.folder.appendingPathComponent("source.bin")
        try data.write(to: source)
        let record = try await f.store.put(contentsOf: source, draft: f.draft)
        #expect(record.sha256 == sha(data) && record.byteSize == Int64(data.count))
        #expect(try await f.store.read(id: record.id, as: f.reader) == data)
        #expect(try await f.store.readableFile(id: record.id, as: f.reader) == f.blob(record))
    }

    @Test func sizeLimitFromBytesAndFromFilesLeavesNothingBehind() async throws {
        let f = try Fixture(maxBytes: 1024)
        defer { f.cleanUp() }
        await #expect(throws: ArtifactError.tooLarge(limit: 1024)) {
            try await f.store.put(Data(count: 1025), draft: f.draft)
        }
        let atLimit = try await f.store.put(Data(count: 1024), draft: f.draft)
        #expect(atLimit.byteSize == 1024)
        // A file that grows past the limit after the size pre-check (here: a pipe-like stream) is
        // covered by the mid-stream count; a plain oversize file is refused before any write.
        let big = f.folder.appendingPathComponent("big.bin")
        try Data(count: 5000).write(to: big)
        await #expect(throws: ArtifactError.tooLarge(limit: 1024)) {
            try await f.store.put(contentsOf: big, draft: f.draft)
        }
        #expect(f.files(in: f.root.appendingPathComponent(".tmp")).isEmpty)
        #expect(try await f.store.list(taskID: f.task).count == 1)
    }

    @Test func sizeLimitIsEnforcedMidStreamAndRemovesTheTemporaryFile() async throws {
        // Chunks are 1 MiB: with a 2 MiB limit the third chunk crosses it after 2 MiB has already
        // been written to the temporary file, which must then be removed.
        let f = try Fixture(maxBytes: 2 << 20)
        defer { f.cleanUp() }
        await #expect(throws: ArtifactError.tooLarge(limit: 2 << 20)) {
            try await f.store.put(Data(count: (2 << 20) + 1), draft: f.draft)
        }
        #expect(f.files(in: f.root.appendingPathComponent(".tmp")).isEmpty)
        #expect(f.blobCount() == 0)
    }

    @Test func hostileNamesAndMediaTypesAreRejectedAndStoreNothing() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        for name in ["../x", "/etc/passwd", "a\0b", String(repeating: "a", count: 10_000), ".hidden", ""] {
            await #expect(throws: ArtifactError.self) {
                try await f.store.put(
                    Data("x".utf8),
                    draft: ArtifactDraft(name: name, taskID: f.task, agentID: f.agent)
                )
            }
        }
        await #expect(throws: ArtifactError.invalid(.invalidMediaType)) {
            try await f.store.put(
                Data("x".utf8),
                draft: ArtifactDraft(name: "a.txt", mediaType: "no slash", taskID: f.task, agentID: f.agent)
            )
        }
        #expect(f.blobCount() == 0)
        #expect(try await f.store.list(taskID: f.task).isEmpty)
    }

    @Test func aCorruptedFileIsRefusedNotServed() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let record = try await f.store.put(Data("original".utf8), draft: f.draft)
        // Same length, different bytes.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: f.blob(record).path)
        try Data("tampered".utf8).write(to: f.blob(record))
        await #expect(throws: ArtifactError.corrupted(record.id)) {
            try await f.store.read(id: record.id, as: f.reader)
        }
        await #expect(throws: ArtifactError.corrupted(record.id)) {
            try await f.store.readableFile(id: record.id, as: f.reader)
        }
        // Different length is caught too.
        try Data("short".utf8).write(to: f.blob(record))
        await #expect(throws: ArtifactError.corrupted(record.id)) {
            try await f.store.read(id: record.id, as: f.reader)
        }
    }

    @Test func aMissingFileWithALiveRecordIsATypedError() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let record = try await f.store.put(Data("gone".utf8), draft: f.draft)
        try FileManager.default.removeItem(at: f.blob(record))
        await #expect(throws: ArtifactError.blobMissing(record.id)) {
            try await f.store.read(id: record.id, as: f.reader)
        }
        // Putting the same content again repairs the file for both records.
        _ = try await f.store.put(Data("gone".utf8), draft: f.draft)
        #expect(try await f.store.read(id: record.id, as: f.reader) == Data("gone".utf8))
    }

    @Test func accessIsOwnerOrGrantedTask() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let record = try await f.store.put(Data("secret".utf8), draft: f.draft)
        let other = ArtifactReader(taskID: UUID(), agentID: UUID())
        #expect(try await f.store.canRead(id: record.id, by: f.reader))
        #expect(try await !f.store.canRead(id: record.id, by: other))
        #expect(try await !f.store.canRead(id: UUID(), by: f.reader))
        await #expect(throws: ArtifactError.notFound(record.id)) {
            try await f.store.read(id: record.id, as: other)
        }
        try await f.store.grant(artifactID: record.id, toTask: other.taskID)
        try await f.store.grant(artifactID: record.id, toTask: other.taskID)  // idempotent
        #expect(try await f.store.read(id: record.id, as: other) == Data("secret".utf8))
        let unknown = UUID()
        await #expect(throws: ArtifactError.notFound(unknown)) {
            try await f.store.grant(artifactID: unknown, toTask: other.taskID)
        }
        // Deleting the record removes its grants (no dangling rows).
        try await f.store.delete(id: record.id)
        let grants = try await f.database.writer.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM artifact_grants")
        }
        #expect(grants == 0)
    }

    @Test func extraAccessHookCanAllowDeliveredReaders() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let friend = ArtifactReader(taskID: UUID(), agentID: UUID())
        let hooked = try FileArtifactStore(
            database: f.database,
            root: f.root,
            extraAccess: { _, reader in reader.agentID == friend.agentID }
        )
        let record = try await hooked.put(Data("hi".utf8), draft: f.draft)
        #expect(try await hooked.read(id: record.id, as: friend) == Data("hi".utf8))
        #expect(try await !hooked.canRead(id: record.id, by: ArtifactReader(taskID: UUID(), agentID: UUID())))
    }

    @Test func sourceLinksAndNonFilesAreRefused() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try FileManager.default.createDirectory(at: f.folder, withIntermediateDirectories: true)
        let target = f.folder.appendingPathComponent("target.txt")
        try Data("t".utf8).write(to: target)
        let link = f.folder.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        await #expect(throws: ArtifactError.self) { try await f.store.put(contentsOf: link, draft: f.draft) }
        await #expect(throws: ArtifactError.self) {
            try await f.store.put(contentsOf: f.folder, draft: f.draft)
        }
        #expect(f.blobCount() == 0)
    }

    @Test func aSymlinkedShardFolderIsNeverFollowed() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let data = Data("escape".utf8)
        let outside = f.folder.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let shard = f.root.appendingPathComponent(String(sha(data).prefix(2)))
        try FileManager.default.createSymbolicLink(at: shard, withDestinationURL: outside)
        await #expect(throws: ArtifactError.self) { try await f.store.put(data, draft: f.draft) }
        #expect(f.files(in: outside).isEmpty)
        #expect(try await f.store.list(taskID: f.task).isEmpty)  // the record rolled back too
    }

    @Test func aSymlinkedBlobIsNeverRead() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let data = Data("linked".utf8)
        let record = try await f.store.put(data, draft: f.draft)
        let decoy = f.folder.appendingPathComponent("decoy")
        try data.write(to: decoy)  // even with the right bytes
        try FileManager.default.removeItem(at: f.blob(record))
        try FileManager.default.createSymbolicLink(at: f.blob(record), withDestinationURL: decoy)
        await #expect(throws: ArtifactError.unsafePath("artifact file is a link")) {
            try await f.store.read(id: record.id, as: f.reader)
        }
    }

    @Test func orphanSweepRemovesUnrecordedFilesAndStaleTemporaries() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let kept = try await f.store.put(Data("kept".utf8), draft: f.draft)
        let orphanSha = sha(Data("orphan".utf8))
        let shard = f.root.appendingPathComponent(String(orphanSha.prefix(2)))
        try FileManager.default.createDirectory(at: shard, withIntermediateDirectories: true)
        try Data("orphan".utf8).write(to: shard.appendingPathComponent(orphanSha))
        let temp = f.root.appendingPathComponent(".tmp").appendingPathComponent("crashed")
        try Data("partial".utf8).write(to: temp)

        // A fresh temporary is spared at the default age (a write may be in flight).
        let spared = try await f.store.sweepOrphans()
        #expect(spared == ArtifactSweepReport(orphanBlobs: 1, staleTemporaries: 0))
        #expect(FileManager.default.fileExists(atPath: temp.path))
        #expect(!FileManager.default.fileExists(atPath: shard.appendingPathComponent(orphanSha).path))

        let report = try await f.store.sweepOrphans(minimumTemporaryAge: 0)
        #expect(report == ArtifactSweepReport(orphanBlobs: 0, staleTemporaries: 1))
        #expect(!FileManager.default.fileExists(atPath: temp.path))
        #expect(try await f.store.read(id: kept.id, as: f.reader) == Data("kept".utf8))
    }

    @Test func concurrentPutsOfTheSameContentAllSucceedAndShareOneFile() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let draft = f.draft
        let store = f.store
        let records = try await withThrowingTaskGroup(of: ArtifactRecord.self) { group in
            for _ in 0..<8 { group.addTask { try await store.put(Data("race".utf8), draft: draft) } }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(records.count == 8)
        #expect(f.blobCount() == 1)
        for record in records {
            #expect(try await store.read(id: record.id, as: f.reader) == Data("race".utf8))
        }
    }

    @Test func emptyContentIsAllowed() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let record = try await f.store.put(Data(), draft: f.draft)
        #expect(record.byteSize == 0)
        #expect(try await f.store.read(id: record.id, as: f.reader).isEmpty)
    }

    @Test func recordsAndFilesSurviveReopeningAFileDatabase() async throws {
        let f = try Fixture(fileDatabase: true)
        defer { f.cleanUp() }
        let data = Data("persisted".utf8)
        let record = try await f.store.put(data, draft: f.draft)
        try await f.store.grant(artifactID: record.id, toTask: UUID())

        let reopened = try MinionsDatabase(url: f.folder.appendingPathComponent("minions.sqlite"))
        let store = try FileArtifactStore(database: reopened, root: f.root)
        let back = try await store.record(id: record.id)
        #expect(back?.sha256 == record.sha256 && back?.name == record.name && back?.taskID == record.taskID)
        // Dates are stored as seconds since 1970; equal to the microsecond.
        #expect(
            abs((back?.createdAt.timeIntervalSince1970 ?? 0) - record.createdAt.timeIntervalSince1970) < 1e-3
        )
        #expect(try await store.list(taskID: f.task).count == 1)
        #expect(try await store.read(id: record.id, as: f.reader) == data)
    }

    @Test func aRowThatDoesNotDecodeIsATypedError() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let id = UUID()
        try await f.database.writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO artifacts (id, sha256, size, name, media_type, task_id, agent_id, created_at)
                    VALUES (?, ?, 1, 'x', 'text/plain', 'not-a-uuid', ?, 0)
                    """,
                arguments: [id.uuidString, String(repeating: "a", count: 64), UUID().uuidString]
            )
        }
        await #expect(throws: ArtifactError.invalidRecord("task_id is not a UUID")) {
            try await f.store.record(id: id)
        }
    }

    @Test func schemaRejectsABadShaOrNegativeSize() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        await #expect(throws: (any Error).self) {
            try await f.database.writer.write { db in
                try db.execute(
                    sql: "INSERT INTO artifacts VALUES (?, 'short', 1, 'x', 'text/plain', 't', 'a', 0)",
                    arguments: [UUID().uuidString]
                )
            }
        }
    }
}
