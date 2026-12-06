import Foundation

/// A secret value (a service token or password). It is never logged, printed or encoded: its
/// descriptions and reflection show only `Secret(redacted)`. The one way to read the bytes is
/// `bytes`, and callers must hand them straight to a store, never to a log, error or prompt.
/// Deliberately not `Codable`.
public struct Secret: Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    private let storage: Data

    public init(_ value: String) {
        self.storage = Data(value.utf8)
    }

    public init(bytes: Data) {
        self.storage = bytes
    }

    /// The secret's bytes. Only credential stores should call this.
    public var bytes: Data { storage }

    public var description: String { "Secret(redacted)" }
    public var debugDescription: String { "Secret(redacted)" }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// The name a credential is stored under, for example `integration.github`. Names are ASCII
/// letters, digits, `.`, `_` and `-`, one to 128 characters, so they are safe as Keychain
/// account names and in any identifier a user can type.
public struct CredentialKey: Sendable, Hashable, CustomStringConvertible {
    public static let maximumLength = 128

    public let name: String

    /// Throws `CredentialKeyError` for an empty, over-long or disallowed name. The error never
    /// echoes the name back.
    public init(_ name: String) throws {
        guard !name.isEmpty else { throw CredentialKeyError.empty }
        guard name.utf8.count <= Self.maximumLength else {
            throw CredentialKeyError.tooLong(maximum: Self.maximumLength)
        }
        guard name.utf8.allSatisfy(Self.isAllowed) else { throw CredentialKeyError.invalidCharacter }
        self.name = name
    }

    public var description: String { name }

    private static func isAllowed(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "."), UInt8(ascii: "_"),
            UInt8(ascii: "-"):
            return true
        default:
            return false
        }
    }
}

public enum CredentialKeyError: Error, Sendable, Equatable {
    case empty
    case tooLong(maximum: Int)
    case invalidCharacter
}

/// Named secrets kept outside the database: the Keychain in the app, memory in tests and the stub
/// backend. Values go in; only names come back out of `keys()`.
public protocol CredentialStore: Sendable {
    /// Stores or replaces the secret under `key`.
    func set(_ secret: Secret, for key: CredentialKey) async throws
    /// The secret under `key`, or nil when there is none.
    func secret(for key: CredentialKey) async throws -> Secret?
    /// Removes the secret under `key`. Removing a missing key is not an error.
    func remove(_ key: CredentialKey) async throws
    /// The names of every stored credential, sorted. Never the values.
    func keys() async throws -> [CredentialKey]
}

/// An in-memory `CredentialStore` for tests and the stub backend. Nothing is persisted.
public actor InMemoryCredentialStore: CredentialStore {
    private var secrets: [CredentialKey: Secret] = [:]

    public init() {}

    public func set(_ secret: Secret, for key: CredentialKey) {
        secrets[key] = secret
    }

    public func secret(for key: CredentialKey) -> Secret? {
        secrets[key]
    }

    public func remove(_ key: CredentialKey) {
        secrets[key] = nil
    }

    public func keys() -> [CredentialKey] {
        secrets.keys.sorted { $0.name < $1.name }
    }
}
