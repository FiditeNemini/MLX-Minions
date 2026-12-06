import Foundation

// RT-016 (storage part): task-owned artifacts. Pure value types and the validation rules for
// everything a model can influence. An artifact's display name is untrusted input: it is checked
// here and is never used to build a file path (files are named by their SHA-256).

/// One stored artifact: immutable content (named by its SHA-256) plus who made it and when.
public struct ArtifactRecord: Sendable, Codable, Hashable, Identifiable {
    public var id: UUID
    /// Lowercase hex SHA-256 of the content.
    public var sha256: String
    public var byteSize: Int64
    /// Display name only; validated by `ArtifactRules.validateName`.
    public var name: String
    /// Normalised `type/subtype`, lowercase, no parameters.
    public var mediaType: String
    /// The task that owns (produced) the artifact. Plain id; tasks live in another area.
    public var taskID: UUID
    public var agentID: UUID
    public var createdAt: Date

    public init(
        id: UUID,
        sha256: String,
        byteSize: Int64,
        name: String,
        mediaType: String,
        taskID: UUID,
        agentID: UUID,
        createdAt: Date
    ) {
        self.id = id
        self.sha256 = sha256
        self.byteSize = byteSize
        self.name = name
        self.mediaType = mediaType
        self.taskID = taskID
        self.agentID = agentID
        self.createdAt = createdAt
    }
}

/// Why an artifact field was refused.
public enum ArtifactValidationError: Error, Equatable, Sendable {
    case emptyName
    case nameTooLong(limit: Int)
    /// Anything outside ASCII letters, digits, `.`, `_` and `-`: path separators, control
    /// characters, NUL, spaces and non-ASCII are all refused rather than sanitised.
    case nameHasDisallowedCharacter
    case nameStartsWithDot
    case invalidMediaType
    case invalidSHA256
}

public enum ArtifactRules {
    /// Display names are at most this many bytes (Minions: 100).
    public static let maxNameLength = 100
    public static let maxMediaTypeLength = 127
    /// Default per-artifact size limit (Minions: 1 MiB).
    public static let defaultMaxBytes: Int64 = 1 << 20
    public static let defaultMediaType = "application/octet-stream"

    /// Names are rejected, not sanitised: a model that asks for `../x` gets a clear error and can
    /// pick a plain name, and what is stored is exactly what was asked for. Same character set as
    /// Minions: `[A-Za-z0-9._-]`, 1...100 bytes, no leading dot.
    public static func validateName(_ name: String) throws(ArtifactValidationError) -> String {
        let bytes = name.utf8
        guard !bytes.isEmpty else { throw .emptyName }
        guard bytes.count <= maxNameLength else { throw .nameTooLong(limit: maxNameLength) }
        guard bytes.allSatisfy(isNameByte) else { throw .nameHasDisallowedCharacter }
        guard bytes.first != UInt8(ascii: ".") else { throw .nameStartsWithDot }
        return name
    }

    /// `type/subtype` (RFC 6838 token characters), no parameters; returned lowercased.
    public static func validateMediaType(_ value: String) throws(ArtifactValidationError) -> String {
        let bytes = Array(value.lowercased().utf8)
        let slash = UInt8(ascii: "/")
        guard !bytes.isEmpty, bytes.count <= maxMediaTypeLength,
            bytes.filter({ $0 == slash }).count == 1,
            bytes.first != slash, bytes.last != slash,
            bytes.allSatisfy({ $0 == slash || isMediaTypeByte($0) })
        else { throw .invalidMediaType }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// 64 lowercase hex characters.
    public static func isValidSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy(isLowerHex)
    }

    public static func validateSHA256(_ value: String) throws(ArtifactValidationError) -> String {
        guard isValidSHA256(value) else { throw .invalidSHA256 }
        return value
    }

    private static func isLowerHex(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66)
    }

    private static func isNameByte(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
            || b == UInt8(ascii: ".") || b == UInt8(ascii: "_") || b == UInt8(ascii: "-")
    }

    private static func isMediaTypeByte(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x7A) || "!#$&^_.+-".utf8.contains(b)
    }
}
