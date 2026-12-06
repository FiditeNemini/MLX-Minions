import Foundation
import MinionsCore

// RT-016 (storage part). The engine-facing contract for task-owned artifacts; the SQLite + files
// implementation is `FileArtifactStore` in MinionsStore. The model-facing tools, message
// attachments and delivery are Phase 3 and build on this.

/// What a caller supplies to store an artifact. The id, size, hash and time are the store's.
public struct ArtifactDraft: Sendable, Equatable {
    public var name: String
    public var mediaType: String
    public var taskID: UUID
    public var agentID: UUID

    public init(
        name: String,
        mediaType: String = ArtifactRules.defaultMediaType,
        taskID: UUID,
        agentID: UUID
    ) {
        self.name = name
        self.mediaType = mediaType
        self.taskID = taskID
        self.agentID = agentID
    }
}

/// Who is asking to read: a task and the agent running it.
public struct ArtifactReader: Sendable, Equatable {
    public var taskID: UUID
    public var agentID: UUID

    public init(taskID: UUID, agentID: UUID) {
        self.taskID = taskID
        self.agentID = agentID
    }
}

public enum ArtifactError: Error, Equatable, Sendable {
    case invalid(ArtifactValidationError)
    /// The content is larger than the per-artifact limit (in bytes).
    case tooLarge(limit: Int64)
    /// No such artifact, or the reader may not read it (the two are deliberately the same answer,
    /// so a model cannot probe for ids it was not given).
    case notFound(UUID)
    /// The file on disk no longer hashes to the recorded SHA-256. It is never served.
    case corrupted(UUID)
    /// A live record whose content file is gone.
    case blobMissing(UUID)
    /// The source is not a regular file, or the storage folder holds a link or other surprise.
    case unsafePath(String)
    /// A stored row that does not decode (bad UUID, hash or size).
    case invalidRecord(String)
    case io(String)
}

/// Result of an orphan sweep.
public struct ArtifactSweepReport: Sendable, Equatable {
    /// Content files with no record.
    public var orphanBlobs: Int
    /// Leftover temporary files from interrupted writes.
    public var staleTemporaries: Int

    public init(orphanBlobs: Int = 0, staleTemporaries: Int = 0) {
        self.orphanBlobs = orphanBlobs
        self.staleTemporaries = staleTemporaries
    }
}

public protocol ArtifactStore: Sendable {
    /// Stores bytes. Content identical to an existing artifact shares its file.
    func put(_ data: Data, draft: ArtifactDraft) async throws -> ArtifactRecord

    /// Streams a regular file (never a link) into the store, hashing as it goes; refused with
    /// `.tooLarge` mid-stream, leaving nothing behind, if it exceeds the limit.
    func put(contentsOf file: URL, draft: ArtifactDraft) async throws -> ArtifactRecord

    func record(id: UUID) async throws -> ArtifactRecord?

    /// The artifacts a task owns, oldest first.
    func list(taskID: UUID) async throws -> [ArtifactRecord]

    /// Every artifact, newest first, at most `limit` (clamped to 1...1000): the Artifacts page.
    func recent(limit: Int) async throws -> [ArtifactRecord]

    /// Lets another task read an artifact (delegation: a parent's files to a subtask, a finished
    /// subtask's files to its parent). Idempotent.
    func grant(artifactID: UUID, toTask taskID: UUID) async throws
    /// The artifacts other tasks let this task read (see `grant`), oldest first.
    func granted(toTask taskID: UUID) async throws -> [ArtifactRecord]

    /// Whether `reader` may read: the owning task, or a task it was granted to. False for an
    /// unknown id. Delivery through messages is a Phase 3 rule layered on top (see
    /// `FileArtifactStore.init(extraAccess:)`); `read` and `readableFile` throw `.notFound`
    /// when this is false.
    func canRead(id: UUID, by reader: ArtifactReader) async throws -> Bool

    /// The content, re-hashed and matched to the recorded SHA-256 first.
    func read(id: UUID, as reader: ArtifactReader) async throws -> Data

    /// A read-only file holding the content, verified at call time. Do not write to it.
    func readableFile(id: UUID, as reader: ArtifactReader) async throws -> URL

    /// Removes the record (and its grants); the content file goes with the last record using it.
    func delete(id: UUID) async throws

    /// Removes content files with no record and stale temporaries. Run at start-up.
    func sweepOrphans() async throws -> ArtifactSweepReport
}
