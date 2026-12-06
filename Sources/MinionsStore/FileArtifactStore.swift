import CryptoKit
import Foundation
import GRDB
import MinionsCore
import MinionsEngine

/// Artifacts as plain files named by their SHA-256 (`<root>/<first two hex>/<sha256>`) with the
/// records in SQLite (RT-016, storage part).
///
/// - Writes stream into `<root>/.tmp/`, hashing as they go, are fsynced, made read-only (0444)
///   and atomically renamed into place inside the same transaction that inserts the record.
/// - Identical content shares one file; the file goes with the last record that uses it.
/// - Every read re-hashes the file and compares it with the recorded SHA-256.
/// - Nothing is ever opened through a symbolic link, and the display name never reaches a path.
public struct FileArtifactStore: ArtifactStore {
    /// An extra read rule on top of ownership and grants (Phase 3: delivered message
    /// attachments). Called outside any database transaction.
    public typealias ExtraAccess = @Sendable (ArtifactRecord, ArtifactReader) async throws -> Bool

    private let database: MinionsDatabase
    private let root: URL
    private let maxBytes: Int64
    private let now: @Sendable () -> Date
    private let extraAccess: ExtraAccess?

    private static let chunkSize = 1 << 20

    /// - Parameters:
    ///   - root: the artifact folder (created if needed), normally beside the database.
    ///   - maxBytes: the per-artifact size limit.
    public init(
        database: MinionsDatabase,
        root: URL,
        maxBytes: Int64 = ArtifactRules.defaultMaxBytes,
        now: @escaping @Sendable () -> Date = { Date() },
        extraAccess: ExtraAccess? = nil
    ) throws {
        do {
            try FileManager.default.createDirectory(
                at: root,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch { throw ArtifactError.io("Cannot create \(root.path): \(error.localizedDescription)") }
        self.database = database
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
        self.maxBytes = maxBytes
        self.now = now
        self.extraAccess = extraAccess
        try Self.ensureDirectory(self.root.appendingPathComponent(Self.tempName))
    }

    // MARK: ArtifactStore

    public func put(_ data: Data, draft: ArtifactDraft) async throws -> ArtifactRecord {
        try await guarded {
            let checked = try Self.check(draft)
            // No pre-check here: the limit is enforced while streaming, the same path as files.
            var offset = 0
            let staged = try stage {
                guard offset < data.count else { return nil }
                let end = min(offset + Self.chunkSize, data.count)
                defer { offset = end }
                return data[data.startIndex.advanced(by: offset)..<data.startIndex.advanced(by: end)]
            }
            return try await commit(staged, draft: checked)
        }
    }

    public func put(contentsOf file: URL, draft: ArtifactDraft) async throws -> ArtifactRecord {
        try await guarded {
            let checked = try Self.check(draft)
            let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                if errno == ELOOP { throw ArtifactError.unsafePath("\(file.lastPathComponent) is a link") }
                throw ArtifactError.io("Cannot open \(file.lastPathComponent): \(Self.errnoText())")
            }
            defer { close(fd) }
            var st = stat()
            guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
                throw ArtifactError.unsafePath("\(file.lastPathComponent) is not a regular file")
            }
            guard Int64(st.st_size) <= maxBytes else { throw ArtifactError.tooLarge(limit: maxBytes) }
            var buffer = [UInt8](repeating: 0, count: Self.chunkSize)
            let staged = try stage {
                let n = Self.retrying {
                    buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                }
                guard n >= 0 else { throw ArtifactError.io("Cannot read source: \(Self.errnoText())") }
                return n == 0 ? nil : Data(buffer[0..<n])
            }
            return try await commit(staged, draft: checked)
        }
    }

    public func record(id: UUID) async throws -> ArtifactRecord? {
        try await guarded { try await database.writer.read { try Self.fetch($0, id: id) } }
    }

    public func list(taskID: UUID) async throws -> [ArtifactRecord] {
        try await guarded {
            try await database.writer.read { db in
                try Row.fetchAll(
                    db,
                    sql: "SELECT * FROM artifacts WHERE task_id = ? ORDER BY created_at, rowid",
                    arguments: [taskID.uuidString]
                ).map(Self.decode)
            }
        }
    }

    public func recent(limit: Int) async throws -> [ArtifactRecord] {
        let limit = min(max(limit, 1), 1000)
        return try await guarded {
            try await database.writer.read { db in
                try Row.fetchAll(
                    db,
                    sql: "SELECT * FROM artifacts ORDER BY created_at DESC, rowid DESC LIMIT ?",
                    arguments: [limit]
                ).map(Self.decode)
            }
        }
    }

    public func grant(artifactID: UUID, toTask taskID: UUID) async throws {
        try await guarded {
            try await database.writer.write { db in
                guard try Self.fetch(db, id: artifactID) != nil else {
                    throw ArtifactError.notFound(artifactID)
                }
                try db.execute(
                    sql: "INSERT OR IGNORE INTO artifact_grants (artifact_id, task_id) VALUES (?, ?)",
                    arguments: [artifactID.uuidString, taskID.uuidString]
                )
            }
        }
    }

    public func granted(toTask taskID: UUID) async throws -> [ArtifactRecord] {
        try await guarded {
            try await database.writer.read { db in
                try Row.fetchAll(
                    db,
                    sql: """
                        SELECT a.* FROM artifacts a JOIN artifact_grants g ON g.artifact_id = a.id
                        WHERE g.task_id = ? ORDER BY a.created_at, a.rowid
                        """,
                    arguments: [taskID.uuidString]
                ).map(Self.decode)
            }
        }
    }

    public func canRead(id: UUID, by reader: ArtifactReader) async throws -> Bool {
        try await guarded {
            guard let record = try await record(id: id) else { return false }
            return try await mayRead(record, reader)
        }
    }

    public func read(id: UUID, as reader: ArtifactReader) async throws -> Data {
        try await guarded {
            let record = try await authorised(id, reader)
            return try verifiedContent(of: record, collect: true) ?? Data()
        }
    }

    public func readableFile(id: UUID, as reader: ArtifactReader) async throws -> URL {
        try await guarded {
            let record = try await authorised(id, reader)
            _ = try verifiedContent(of: record, collect: false)
            return blobURL(record.sha256)
        }
    }

    public func delete(id: UUID) async throws {
        try await guarded {
            let root = self.root
            try await database.writer.write { db in
                guard
                    let sha = try String.fetchOne(
                        db,
                        sql: "SELECT sha256 FROM artifacts WHERE id = ?",
                        arguments: [id.uuidString]
                    )
                else { throw ArtifactError.notFound(id) }
                try db.execute(sql: "DELETE FROM artifacts WHERE id = ?", arguments: [id.uuidString])
                let remaining =
                    try Int.fetchOne(
                        db,
                        sql: "SELECT count(*) FROM artifacts WHERE sha256 = ?",
                        arguments: [sha]
                    ) ?? 0
                // Done inside the transaction so a concurrent `put` of the same content (which
                // installs its file in its own transaction) can never lose its file.
                if remaining == 0 { Self.removeInternal(Self.blobURL(root, sha)) }
            }
        }
    }

    public func sweepOrphans() async throws -> ArtifactSweepReport {
        try await sweepOrphans(minimumTemporaryAge: 3600)
    }

    /// Removes content files with no record, and temporaries older than `minimumTemporaryAge`
    /// seconds (a write in flight is younger). Content files are only removed inside a write
    /// transaction, so a `put` installing its file cannot be swept.
    public func sweepOrphans(minimumTemporaryAge: TimeInterval) async throws -> ArtifactSweepReport {
        try await guarded {
            let root = self.root
            let cutoff = now().addingTimeInterval(-minimumTemporaryAge)
            var report = ArtifactSweepReport()
            for entry in Self.entries(of: root.appendingPathComponent(Self.tempName)) {
                guard let st = Self.lstatOf(entry), (st.st_mode & S_IFMT) != S_IFDIR else { continue }
                let modified = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
                if modified <= cutoff, Self.removeInternal(entry) { report.staleTemporaries += 1 }
            }
            var candidates: [(url: URL, sha: String?)] = []
            for shard in Self.entries(of: root) {
                let prefix = shard.lastPathComponent
                guard prefix.utf8.count == 2,
                    ArtifactRules.isValidSHA256(prefix + String(repeating: "0", count: 62)),
                    let st = Self.lstatOf(shard), (st.st_mode & S_IFMT) == S_IFDIR
                else { continue }
                for blob in Self.entries(of: shard) {
                    let name = blob.lastPathComponent
                    let regular = Self.lstatOf(blob).map { ($0.st_mode & S_IFMT) == S_IFREG } ?? false
                    let valid = regular && ArtifactRules.isValidSHA256(name) && name.hasPrefix(prefix)
                    candidates.append((blob, valid ? name : nil))
                }
            }
            let found = candidates
            let removed = try await database.writer.write { db in
                var count = 0
                for (url, sha) in found {
                    if let sha {
                        let used =
                            try Int.fetchOne(
                                db,
                                sql: "SELECT count(*) FROM artifacts WHERE sha256 = ?",
                                arguments: [sha]
                            ) ?? 0
                        if used > 0 { continue }
                    }
                    // Not a content file (a link, odd name): never ours, remove the entry itself.
                    if Self.removeInternal(url) { count += 1 }
                }
                return count
            }
            report.orphanBlobs = removed
            return report
        }
    }

    // MARK: Writing

    private struct Staged {
        var temp: URL
        var sha256: String
        var size: Int64
    }

    private static let tempName = ".tmp"

    private static func check(_ draft: ArtifactDraft) throws -> ArtifactDraft {
        do {
            var checked = draft
            checked.name = try ArtifactRules.validateName(draft.name)
            checked.mediaType = try ArtifactRules.validateMediaType(draft.mediaType)
            return checked
        } catch { throw ArtifactError.invalid(error) }
    }

    /// Streams chunks from `next` into a fresh temp file, hashing and counting. Removes the temp
    /// file on any failure, including the size limit being crossed mid-stream.
    private func stage(_ next: () throws -> Data?) throws -> Staged {
        let folder = root.appendingPathComponent(Self.tempName)
        try Self.ensureDirectory(folder)
        let temp = folder.appendingPathComponent(UUID().uuidString)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ArtifactError.io("Cannot create a temporary file: \(Self.errnoText())") }
        var closed = false
        do {
            var hasher = SHA256()
            var total: Int64 = 0
            while let chunk = try next() {
                try Task.checkCancellation()
                total += Int64(chunk.count)
                guard total <= maxBytes else { throw ArtifactError.tooLarge(limit: maxBytes) }
                hasher.update(data: chunk)
                try Self.writeAll(fd, chunk)
            }
            guard fsync(fd) == 0, fchmod(fd, 0o444) == 0 else {
                throw ArtifactError.io("Cannot finish writing: \(Self.errnoText())")
            }
            closed = true
            guard close(fd) == 0 else { throw ArtifactError.io("Cannot finish writing: \(Self.errnoText())") }
            let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            return Staged(temp: temp, sha256: hex, size: total)
        } catch {
            if !closed { close(fd) }
            unlink(temp.path)
            throw error
        }
    }

    /// Inserts the record and installs the file in one transaction; either both or neither.
    private func commit(_ staged: Staged, draft: ArtifactDraft) async throws -> ArtifactRecord {
        let record = ArtifactRecord(
            id: UUID(),
            sha256: staged.sha256,
            byteSize: staged.size,
            name: draft.name,
            mediaType: draft.mediaType,
            taskID: draft.taskID,
            agentID: draft.agentID,
            // Whole milliseconds, so the stored REAL decodes to exactly the returned Date.
            createdAt: Date(timeIntervalSince1970: (now().timeIntervalSince1970 * 1000).rounded() / 1000)
        )
        let root = self.root
        defer { unlink(staged.temp.path) }  // gone already after a successful rename
        try await database.writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO artifacts (id, sha256, size, name, media_type, task_id, agent_id, created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    record.id.uuidString, record.sha256, record.byteSize, record.name, record.mediaType,
                    record.taskID.uuidString, record.agentID.uuidString,
                    record.createdAt.timeIntervalSince1970,
                ]
            )
            let shard = root.appendingPathComponent(String(record.sha256.prefix(2)))
            try Self.ensureDirectory(shard)
            // Always replacing is deliberate: identical bytes, and it repairs a damaged file.
            guard rename(staged.temp.path, Self.blobURL(root, record.sha256).path) == 0 else {
                throw ArtifactError.io("Cannot install the file: \(Self.errnoText())")
            }
            Self.syncDirectory(shard)
        }
        return record
    }

    // MARK: Reading

    private func authorised(_ id: UUID, _ reader: ArtifactReader) async throws -> ArtifactRecord {
        guard let record = try await record(id: id), try await mayRead(record, reader) else {
            throw ArtifactError.notFound(id)
        }
        return record
    }

    private func mayRead(_ record: ArtifactRecord, _ reader: ArtifactReader) async throws -> Bool {
        if record.taskID == reader.taskID { return true }
        let granted = try await database.writer.read { db in
            try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS (SELECT 1 FROM artifact_grants WHERE artifact_id = ? AND task_id = ?)",
                arguments: [record.id.uuidString, reader.taskID.uuidString]
            ) ?? false
        }
        if granted { return true }
        return try await extraAccess?(record, reader) ?? false
    }

    /// Opens the file without following links, re-hashes it, and compares size and SHA-256 with
    /// the record. The bytes are returned only after they match.
    private func verifiedContent(of record: ArtifactRecord, collect: Bool) throws -> Data? {
        let path = Self.blobURL(root, record.sha256).path
        let shard = root.appendingPathComponent(String(record.sha256.prefix(2)))
        guard let shardStat = Self.lstatOf(shard) else { throw ArtifactError.blobMissing(record.id) }
        guard (shardStat.st_mode & S_IFMT) == S_IFDIR else {
            throw ArtifactError.unsafePath("artifact folder entry is not a directory")
        }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            switch errno {
            case ENOENT: throw ArtifactError.blobMissing(record.id)
            case ELOOP: throw ArtifactError.unsafePath("artifact file is a link")
            default: throw ArtifactError.io("Cannot open artifact: \(Self.errnoText())")
            }
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw ArtifactError.unsafePath("artifact file is not a regular file")
        }
        guard Int64(st.st_size) == record.byteSize else { throw ArtifactError.corrupted(record.id) }
        var hasher = SHA256()
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: Self.chunkSize)
        while true {
            let n = Self.retrying {
                buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            }
            guard n >= 0 else { throw ArtifactError.io("Cannot read artifact: \(Self.errnoText())") }
            if n == 0 { break }
            let chunk = Data(buffer[0..<n])
            hasher.update(data: chunk)
            if collect { collected.append(chunk) }
            try Task.checkCancellation()
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard hex == record.sha256 else { throw ArtifactError.corrupted(record.id) }
        return collect ? collected : nil
    }

    // MARK: Rows

    private static func fetch(_ db: Database, id: UUID) throws -> ArtifactRecord? {
        try Row.fetchOne(db, sql: "SELECT * FROM artifacts WHERE id = ?", arguments: [id.uuidString])
            .map(decode)
    }

    /// Decodes with explicit validation: a row that does not hold valid data is an error, never a
    /// guess.
    private static func decode(_ row: Row) throws -> ArtifactRecord {
        func uuid(_ column: String) throws -> UUID {
            guard let text: String = row[column], let value = UUID(uuidString: text) else {
                throw ArtifactError.invalidRecord("\(column) is not a UUID")
            }
            return value
        }
        guard let sha: String = row["sha256"], ArtifactRules.isValidSHA256(sha) else {
            throw ArtifactError.invalidRecord("sha256 is not 64 lowercase hex characters")
        }
        guard let size: Int64 = row["size"], size >= 0 else {
            throw ArtifactError.invalidRecord("size is negative or missing")
        }
        guard let name: String = row["name"], let mediaType: String = row["media_type"],
            let created: Double = row["created_at"]
        else { throw ArtifactError.invalidRecord("a column is missing") }
        do {
            return ArtifactRecord(
                id: try uuid("id"),
                sha256: sha,
                byteSize: size,
                name: try ArtifactRules.validateName(name),
                mediaType: try ArtifactRules.validateMediaType(mediaType),
                taskID: try uuid("task_id"),
                agentID: try uuid("agent_id"),
                createdAt: Date(timeIntervalSince1970: created)
            )
        } catch let error as ArtifactValidationError {
            throw ArtifactError.invalidRecord("stored \(error)")
        }
    }

    // MARK: Files

    private static func blobURL(_ root: URL, _ sha: String) -> URL {
        root.appendingPathComponent(String(sha.prefix(2))).appendingPathComponent(sha)
    }

    private func blobURL(_ sha: String) -> URL { Self.blobURL(root, sha) }

    /// Creates `url` (0700) if absent; refuses a link or a file where a directory belongs.
    private static func ensureDirectory(_ url: URL) throws {
        if let st = lstatOf(url) {
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                throw ArtifactError.unsafePath("\(url.lastPathComponent) is not a directory")
            }
            return
        }
        guard mkdir(url.path, 0o700) == 0 || errno == EEXIST else {
            throw ArtifactError.io("Cannot create \(url.lastPathComponent): \(errnoText())")
        }
        guard let st = lstatOf(url), (st.st_mode & S_IFMT) == S_IFDIR else {
            throw ArtifactError.unsafePath("\(url.lastPathComponent) is not a directory")
        }
    }

    private static func lstatOf(_ url: URL) -> stat? {
        var st = stat()
        return lstat(url.path, &st) == 0 ? st : nil
    }

    private static func entries(of folder: URL) -> [URL] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        return names.map { folder.appendingPathComponent($0) }
    }

    /// Removes one entry of the app's own artifact storage (a content file or temp file, or a
    /// stray link, which is unlinked rather than followed). This is internal app storage, not a
    /// user file, so plain removal is right: the "move user files to the Trash" rule does not apply.
    @discardableResult
    private static func removeInternal(_ url: URL) -> Bool { unlink(url.path) == 0 }

    private static func syncDirectory(_ url: URL) {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if fd >= 0 {
            _ = fsync(fd)
            close(fd)
        }
    }

    private static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = retrying { Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset) }
                guard n > 0 else { throw ArtifactError.io("Cannot write: \(errnoText())") }
                offset += n
            }
        }
    }

    private static func retrying(_ call: () -> Int) -> Int {
        while true {
            let n = call()
            if n >= 0 || errno != EINTR { return n }
        }
    }

    private static func errnoText() -> String { String(cString: strerror(errno)) }

    /// Maps anything that is not already an `ArtifactError` (database failures) to `.io`;
    /// cancellation passes through.
    private func guarded<T>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch let error as ArtifactError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch { throw ArtifactError.io(error.localizedDescription) }
    }
}
