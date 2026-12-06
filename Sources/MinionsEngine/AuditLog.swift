import Foundation
import MinionsCore

/// Which entries an Audit page shows. Every field narrows; nil means "any".
public struct AuditFilter: Hashable, Sendable {
    public var taskID: UUID?
    public var action: AuditAction?
    public var outcome: AuditOutcome?
    public var agentID: UUID?

    public init(
        taskID: UUID? = nil,
        action: AuditAction? = nil,
        outcome: AuditOutcome? = nil,
        agentID: UUID? = nil
    ) {
        self.taskID = taskID
        self.action = action
        self.outcome = outcome
        self.agentID = agentID
    }

    public static let all = AuditFilter()
}

/// The size and newest hash of the chain.
public struct AuditHead: Hashable, Sendable {
    public var entryCount: Int64
    /// Genesis when the log is empty.
    public var hash: AuditHash

    public init(entryCount: Int64, hash: AuditHash) {
        self.entryCount = entryCount
        self.hash = hash
    }
}

/// The audit trail (ST-007): append-only and hash-chained. The log assigns the sequence number,
/// timestamp, previous hash and hash; callers only say what happened. Entries are never edited or
/// removed, and the chain is what proves it.
public protocol AuditLog: Sendable {
    /// Redacts the draft's detail, seals it onto the end of the chain and stores it, atomically.
    /// Appends are serialised: concurrent callers get distinct, consecutive sequence numbers.
    /// Throws `AuditError` when the parent is not an earlier entry.
    @discardableResult
    func append(_ draft: AuditDraft) async throws -> AuditEntry

    /// Entries matching `filter`, newest first. `before` pages: only entries with a lower
    /// sequence number. `limit` is clamped to 1...1000.
    func entries(matching filter: AuditFilter, before: Int64?, limit: Int) async throws -> [AuditEntry]

    /// The number of entries and the newest hash, for comparing against an export or a backup.
    func head() async throws -> AuditHead

    /// Re-walks the whole chain and reports the first entry that does not check out.
    func verify() async throws -> AuditVerification

    /// Writes every entry as JSON lines (`AuditChain.exportLine`) to a new file readable only by
    /// the owner. Throws `AuditError.exportDestinationExists` rather than overwrite. Returns the
    /// head at the time of export, so the file can be checked with `AuditChain.verifyExport`.
    func export(to url: URL) async throws -> AuditHead

    /// Teaches the log a secret value that must never appear in an entry. Ignored when shorter
    /// than `AuditRedactor.minimumSecretLength`.
    func registerSecret(_ secret: String) async
}
