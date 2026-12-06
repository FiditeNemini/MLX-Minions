import CryptoKit
import Foundation

// The audit trail's data model and its pure chain logic (ST-007). An append-only, hash-chained
// record of every agent and operator action. Nothing here touches storage: the store assigns the
// sequence, previous hash and hash with `AuditChain.seal`, and anyone can re-check a sequence of
// entries (or an export) with `AuditChain.verify`.

// MARK: - Vocabulary

/// Who acted: an agent (with the name it ran under), the operator, or Minions itself
/// (scheduler, recovery, delivery).
public enum AuditActor: Codable, Hashable, Sendable {
    case agent(id: UUID, name: String)
    case user
    case system
}

/// The audited actions. Mirrors Minions' audit vocabulary; raw values are part of the hash, so
/// they are never renamed (add a case instead).
public enum AuditAction: String, Codable, CaseIterable, Sendable {
    case taskCreated = "task_created"
    case taskEdited = "task_edited"
    case taskMoved = "task_moved"
    case taskDeleted = "task_deleted"
    case taskDelegated = "task_delegated"
    case taskContinued = "task_continued"
    case taskAnswered = "task_answered"
    case taskCancelled = "task_cancelled"
    case runStarted = "run_started"
    case runFinished = "run_finished"
    case modelCall = "model_call"
    case toolCall = "tool_call"
    case toolResult = "tool_result"
    case changesApplied = "changes_applied"
    case agentSaved = "agent_saved"
    case agentDeleted = "agent_deleted"
    case projectSaved = "project_saved"
    case projectDeleted = "project_deleted"
    case templateSaved = "template_saved"
    case templateDeleted = "template_deleted"
    case scheduleSaved = "schedule_saved"
    case scheduleDeleted = "schedule_deleted"
    case settingsSaved = "settings_saved"
    case appearanceSaved = "appearance_saved"
    case dashboardSaved = "dashboard_saved"
    case brokerSaved = "broker_saved"
    case vpnSaved = "vpn_saved"
    case vpnDeleted = "vpn_deleted"
    case tuningStarted = "tuning_started"
    case tuningFinished = "tuning_finished"
    case tuningApproved = "tuning_approved"
    case benchmarkStarted = "benchmark_started"
    case benchmarkFinished = "benchmark_finished"
    case benchmarkDeleted = "benchmark_deleted"
    case backupCreated = "backup_created"
    case setupFinished = "setup_finished"
    /// A host-side capability (network, secret, folder) was granted or revoked for a task.
    case grantChanged = "grant_changed"
    /// A web search or page fetch (ST-004): what was asked for and how it ended (D-029).
    case webRequest = "web_request"
    /// The user staged an artifact into a stopped task's isolated copy for review (RT-016).
    case artifactStaged = "artifact_staged"
    /// The user saved an artifact to a file of their choosing (RT-016).
    case artifactExported = "artifact_exported"
    /// toolsets (D-043): an agent proposed a toolset; the user built, published or rejected it.
    case toolsetProposed = "toolset_proposed"
    case toolsetBuilt = "toolset_built"
    case toolsetPublished = "toolset_published"
    case toolsetRejected = "toolset_rejected"
    /// p8-skills (RT-018): a skill version saved (made, edited, imported or drafted), deleted or
    /// exported to a folder.
    case skillSaved = "skill_saved"
    case skillDeleted = "skill_deleted"
    case skillExported = "skill_exported"
    /// p8-tuner (RT-005): the user turned a tuning proposal down (approval is `tuningApproved`).
    case tuningRejected = "tuning_rejected"
    /// p8-image-health (OP-002): the app pulled the pinned sandbox image by digest on its own.
    case imageRepaired = "image_repaired"
    /// p9-import (OP-010): the user imported from Minions (counts only).
    case minionsImported = "minions_imported"
    /// p8-tuner: real tasks did clearly worse with an approved tuner change; undoing it is proposed.
    case tuningRollbackProposed = "rollback_proposed"
    /// Safety monitor (D-065): the owner paused every agent, or resumed them.
    case agentsPaused = "agents_paused"
    case agentsResumed = "agents_resumed"
    /// SE-004 (D-102): the user kept or rejected a task as a training example, or cleared it.
    case traceVerdict = "trace_verdict"
    /// SE-004 (D-102): the training dataset was written to a file (counts only).
    case tracesExported = "traces_exported"
    /// Track A (BUG-06): a benchmark run from the app started, or finished (counts only).
    case benchRunStarted = "bench_run_started"
    case benchRunFinished = "bench_run_finished"
}

public enum AuditOutcome: String, Codable, CaseIterable, Sendable {
    case ok
    case error
    case denied
}

// MARK: - Detail payload

/// One value in an audit detail. Deliberately small: no floats (their text form is not canonical),
/// no nesting.
public enum AuditValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case string(String)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Audit detail values are null, bool, integer or string"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        }
    }
}

public enum AuditError: Error, Equatable, Sendable, LocalizedError {
    case detailTooLarge(String)
    case invalidParent(Int64)
    case malformedRow(sequence: Int64, field: String)
    case invalidExport(String)
    case exportDestinationExists

    public var errorDescription: String? {
        switch self {
        case .detailTooLarge(let why): "The audit detail is too large: \(why)."
        case .invalidParent(let seq): "Audit entry \(seq) is not an earlier entry to link to."
        case .malformedRow(let seq, let field): "Audit entry \(seq) has an unreadable \(field)."
        case .invalidExport(let why): "The audit export is not valid: \(why)."
        case .exportDestinationExists: "The export file already exists."
        }
    }
}

/// A small structured payload naming what happened. It carries ids, counts, names and short
/// reasons, never secrets or whole file or model contents; size limits are enforced on creation
/// and on decoding.
public struct AuditDetail: Codable, Hashable, Sendable {
    public static let maxEntries = 64
    public static let maxKeyBytes = 64
    public static let maxStringBytes = 8 * 1024
    public static let maxTotalBytes = 32 * 1024

    public let values: [String: AuditValue]

    public static let empty = AuditDetail(unchecked: [:])

    public init(_ values: [String: AuditValue] = [:]) throws {
        guard values.count <= Self.maxEntries else {
            throw AuditError.detailTooLarge("more than \(Self.maxEntries) entries")
        }
        var total = 0
        for (key, value) in values {
            let keyBytes = key.utf8.count
            guard keyBytes > 0, keyBytes <= Self.maxKeyBytes else {
                throw AuditError.detailTooLarge("a key is empty or longer than \(Self.maxKeyBytes) bytes")
            }
            total += keyBytes
            if case .string(let text) = value {
                guard text.utf8.count <= Self.maxStringBytes else {
                    throw AuditError.detailTooLarge("a value is longer than \(Self.maxStringBytes) bytes")
                }
                total += text.utf8.count
            }
        }
        guard total <= Self.maxTotalBytes else {
            throw AuditError.detailTooLarge("more than \(Self.maxTotalBytes) bytes in all")
        }
        self.values = values
    }

    private init(unchecked values: [String: AuditValue]) {
        self.values = values
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.singleValueContainer().decode([String: AuditValue].self)
        try self.init(values)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(values)
    }
}

// MARK: - Redaction

/// Drops values under secret-looking keys and blanks registered secret values wherever they
/// appear in a string, before an entry is hashed or stored.
public struct AuditRedactor: Sendable {
    public static let placeholder = "[redacted]"
    /// Shorter secrets are ignored: blanking a 3-character string would mangle ordinary text.
    public static let minimumSecretLength = 8

    private static let secretWords = [
        "secret", "password", "apikey", "authorization", "credential", "viewercode",
    ]

    public var secrets: Set<String>

    public init(secrets: Set<String> = []) {
        self.secrets = secrets
    }

    /// Keys ending in "token" are secrets; "tokens" are counts.
    public static func isSecretKey(_ key: String) -> Bool {
        let normal = key.lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
        return normal.hasSuffix("token") || normal == "key" || secretWords.contains { normal.contains($0) }
    }

    public mutating func register(_ secret: String) {
        if secret.utf8.count >= Self.minimumSecretLength { secrets.insert(secret) }
    }

    public func redact(_ detail: AuditDetail) throws -> AuditDetail {
        var out: [String: AuditValue] = [:]
        for (key, value) in detail.values {
            switch value {
            case .null, .bool(false):
                out[key] = value
            case _ where Self.isSecretKey(key):
                out[key] = .string(Self.placeholder)
            case .string(var text):
                for secret in secrets where text.contains(secret) {
                    text = text.replacingOccurrences(of: secret, with: Self.placeholder)
                }
                out[key] = .string(text)
            default:
                out[key] = value
            }
        }
        return try AuditDetail(out)
    }
}

// MARK: - Hash and entry

/// A SHA-256 digest, written as 64 lower-case hex digits.
public struct AuditHash: Hashable, Sendable, Codable, CustomStringConvertible {
    public let bytes: [UInt8]

    /// The link every chain starts from: SHA-256 of a fixed label, so no entry can claim it.
    public static let genesis = AuditHash(
        bytes: Array(SHA256.hash(data: Data("minions.audit.genesis.v1".utf8)))
    )

    public init(bytes: [UInt8]) {
        precondition(bytes.count == 32, "A SHA-256 digest is 32 bytes")
        self.bytes = bytes
    }

    public init?(hex: String) {
        let digits = Array(hex.utf8)
        guard digits.count == 64 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(32)
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: c - 48
            case 97...102: c - 87
            default: nil
            }
        }
        for i in stride(from: 0, to: 64, by: 2) {
            guard let high = nibble(digits[i]), let low = nibble(digits[i + 1]) else { return nil }
            out.append(high << 4 | low)
        }
        self.init(bytes: out)
    }

    public var hex: String { bytes.map { String(format: "%02x", $0) }.joined() }
    public var description: String { hex }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let hash = AuditHash(hex: try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Not a SHA-256 hex digest"
            )
        }
        self = hash
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hex)
    }
}

/// What a caller supplies. The store adds the sequence number, timestamp and hashes.
public struct AuditDraft: Hashable, Sendable {
    public var actor: AuditActor
    public var action: AuditAction
    public var outcome: AuditOutcome
    public var taskID: UUID?
    /// An earlier entry this one belongs to (a tool call under its model call).
    public var parentSequence: Int64?
    public var detail: AuditDetail

    public init(
        actor: AuditActor,
        action: AuditAction,
        outcome: AuditOutcome = .ok,
        taskID: UUID? = nil,
        parentSequence: Int64? = nil,
        detail: AuditDetail = .empty
    ) {
        self.actor = actor
        self.action = action
        self.outcome = outcome
        self.taskID = taskID
        self.parentSequence = parentSequence
        self.detail = detail
    }
}

/// One sealed entry of the chain.
public struct AuditEntry: Codable, Hashable, Sendable, Identifiable {
    public var sequence: Int64
    /// Milliseconds since the Unix epoch.
    public var timestampMs: Int64
    public var actor: AuditActor
    public var action: AuditAction
    public var outcome: AuditOutcome
    public var taskID: UUID?
    public var parentSequence: Int64?
    public var detail: AuditDetail
    public var previousHash: AuditHash
    public var hash: AuditHash

    public var id: Int64 { sequence }

    public init(
        sequence: Int64,
        timestampMs: Int64,
        actor: AuditActor,
        action: AuditAction,
        outcome: AuditOutcome,
        taskID: UUID?,
        parentSequence: Int64?,
        detail: AuditDetail,
        previousHash: AuditHash,
        hash: AuditHash
    ) {
        self.sequence = sequence
        self.timestampMs = timestampMs
        self.actor = actor
        self.action = action
        self.outcome = outcome
        self.taskID = taskID
        self.parentSequence = parentSequence
        self.detail = detail
        self.previousHash = previousHash
        self.hash = hash
    }
}

// MARK: - Verification result

/// Why a chain check stopped.
public enum AuditBreakReason: String, Codable, Sendable {
    /// An entry's sequence number is higher than the next one expected: entries are missing.
    case gap
    /// An entry's sequence number is not above the one before it.
    case reordered
    /// An entry does not link to the hash of the entry before it.
    case brokenLink
    /// An entry's content does not match its own hash.
    case hashMismatch
    /// A stored entry cannot be read back into a valid entry.
    case malformed
}

public struct AuditBreak: Codable, Hashable, Sendable {
    public var sequence: Int64
    public var reason: AuditBreakReason

    public init(sequence: Int64, reason: AuditBreakReason) {
        self.sequence = sequence
        self.reason = reason
    }
}

public struct AuditVerification: Codable, Hashable, Sendable {
    public var entryCount: Int64
    /// The newest entry's hash; genesis when the chain is empty.
    public var head: AuditHash
    /// The first entry that does not check out, if any.
    public var firstBreak: AuditBreak?

    public var isIntact: Bool { firstBreak == nil }

    public init(entryCount: Int64, head: AuditHash, firstBreak: AuditBreak?) {
        self.entryCount = entryCount
        self.head = head
        self.firstBreak = firstBreak
    }
}

// MARK: - Chain logic

public enum AuditChain {
    /// Bumped (with a new domain tag) only if the encoding ever has to change.
    static let domainTag = Array("minions.audit.entry.v1".utf8)

    /// Seals a draft as entry `sequence` after an entry whose hash is `previousHash`.
    public static func seal(
        _ draft: AuditDraft,
        sequence: Int64,
        timestampMs: Int64,
        previousHash: AuditHash
    ) -> AuditEntry {
        var entry = AuditEntry(
            sequence: sequence,
            timestampMs: timestampMs,
            actor: draft.actor,
            action: draft.action,
            outcome: draft.outcome,
            taskID: draft.taskID,
            parentSequence: draft.parentSequence,
            detail: draft.detail,
            previousHash: previousHash,
            hash: previousHash
        )
        entry.hash = hash(of: entry)
        return entry
    }

    /// SHA-256 over the canonical encoding of everything but the entry's own hash.
    public static func hash(of entry: AuditEntry) -> AuditHash {
        AuditHash(bytes: Array(SHA256.hash(data: canonicalBytes(of: entry))))
    }

    /// The canonical, deterministic encoding hashed for an entry. Written out by hand (not
    /// JSONEncoder, not Date formatting) so it can be re-implemented anywhere:
    ///
    /// - domain tag, then the 32 bytes of the previous hash
    /// - integers: 8 bytes big-endian two's complement; lengths and counts: 4 bytes big-endian
    /// - strings: length, then UTF-8 bytes
    /// - optionals: one byte 0 (absent) or 1 (present) then the value
    /// - actor: tag byte 0 user, 1 system, 2 agent (then 16 UUID bytes and the name string)
    /// - fields in order: sequence, timestampMs, actor, taskID (16 bytes), parentSequence,
    ///   action raw value, outcome raw value, detail
    /// - detail: entry count, then entries sorted by the key's UTF-8 bytes: key string, then a
    ///   tag byte 0 null, 1 bool (one byte), 2 integer, 3 string
    public static func canonicalBytes(of entry: AuditEntry) -> [UInt8] {
        var out = domainTag
        out += entry.previousHash.bytes
        appendInt(entry.sequence, to: &out)
        appendInt(entry.timestampMs, to: &out)
        switch entry.actor {
        case .user: out.append(0)
        case .system: out.append(1)
        case .agent(let id, let name):
            out.append(2)
            out += uuidBytes(id)
            appendString(name, to: &out)
        }
        if let task = entry.taskID {
            out.append(1)
            out += uuidBytes(task)
        } else {
            out.append(0)
        }
        if let parent = entry.parentSequence {
            out.append(1)
            appendInt(parent, to: &out)
        } else {
            out.append(0)
        }
        appendString(entry.action.rawValue, to: &out)
        appendString(entry.outcome.rawValue, to: &out)
        appendCount(entry.detail.values.count, to: &out)
        let keys = entry.detail.values.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        for key in keys {
            appendString(key, to: &out)
            switch entry.detail.values[key] ?? .null {
            case .null: out.append(0)
            case .bool(let value):
                out.append(1)
                out.append(value ? 1 : 0)
            case .int(let value):
                out.append(2)
                appendInt(value, to: &out)
            case .string(let value):
                out.append(3)
                appendString(value, to: &out)
            }
        }
        return out
    }

    private static func appendInt(_ value: Int64, to out: inout [UInt8]) {
        withUnsafeBytes(of: value.bigEndian) { out += $0 }
    }

    private static func appendCount(_ value: Int, to out: inout [UInt8]) {
        withUnsafeBytes(of: UInt32(truncatingIfNeeded: value).bigEndian) { out += $0 }
    }

    private static func appendString(_ value: String, to out: inout [UInt8]) {
        let bytes = Array(value.utf8)
        appendCount(bytes.count, to: &out)
        out += bytes
    }

    private static func uuidBytes(_ id: UUID) -> [UInt8] {
        withUnsafeBytes(of: id.uuid) { Array($0) }
    }

    /// Checks a sequence of entries that starts at the beginning of a chain: sequence numbers
    /// 1, 2, 3 and so on, every link and every hash.
    public static func verify<S: Sequence>(_ entries: S) -> AuditVerification where S.Element == AuditEntry {
        var verifier = AuditChainVerifier()
        for entry in entries where verifier.firstBreak == nil {
            verifier.consume(entry)
        }
        return verifier.result
    }

    /// Checks a JSON-lines export (one entry per line, as `exportLine` writes them).
    public static func verifyExport(_ data: Data) throws -> AuditVerification {
        var verifier = AuditChainVerifier()
        let decoder = JSONDecoder()
        let lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)
        for (index, line) in lines.enumerated() {
            guard let entry = try? decoder.decode(AuditEntry.self, from: Data(line)) else {
                throw AuditError.invalidExport("line \(index + 1) is not an audit entry")
            }
            verifier.consume(entry)
        }
        return verifier.result
    }

    /// One entry as an export line: JSON with sorted keys, no trailing newline.
    public static func exportLine(_ entry: AuditEntry) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(entry)
    }
}

/// Incremental form of `AuditChain.verify`, so a store can stream rows through it. Once a break
/// is found it is kept; later entries are only counted.
public struct AuditChainVerifier: Sendable {
    public private(set) var entryCount: Int64 = 0
    public private(set) var head: AuditHash = .genesis
    public private(set) var firstBreak: AuditBreak?
    private var lastSequence: Int64 = 0

    public init() {}

    public var result: AuditVerification {
        AuditVerification(entryCount: entryCount, head: head, firstBreak: firstBreak)
    }

    /// Records that the stored entry numbered `sequence` could not be read back.
    public mutating func consumeMalformed(sequence: Int64) {
        entryCount += 1
        if firstBreak == nil { firstBreak = AuditBreak(sequence: sequence, reason: .malformed) }
    }

    public mutating func consume(_ entry: AuditEntry) {
        entryCount += 1
        if firstBreak == nil {
            if entry.sequence <= lastSequence {
                firstBreak = AuditBreak(sequence: entry.sequence, reason: .reordered)
            } else if entry.sequence != lastSequence + 1 {
                firstBreak = AuditBreak(sequence: entry.sequence, reason: .gap)
            } else if entry.previousHash != head {
                firstBreak = AuditBreak(sequence: entry.sequence, reason: .brokenLink)
            } else if AuditChain.hash(of: entry) != entry.hash {
                firstBreak = AuditBreak(sequence: entry.sequence, reason: .hashMismatch)
            }
        }
        lastSequence = entry.sequence
        head = entry.hash
    }
}
