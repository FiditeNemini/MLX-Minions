import Foundation
import MinionsEngine
import MinionsTelemetry
import Security

/// A `CredentialStore` in the macOS Keychain: one generic-password item per key, under an injected
/// service name. Items are `AfterFirstUnlockThisDeviceOnly` and never synchronised to iCloud.
/// The data protection keychain is not used, so this runs in the CLI and in tests without
/// entitlements.
public struct KeychainCredentialStore: CredentialStore {
    /// D-119: a telemetry build keeps its own items, so it never reads the normal app's secrets.
    /// Compiled in only there (tel-ci, spec §9: no telemetry strings in a release binary).
    #if MINIONS_DEBUG_TELEMETRY
        public static let defaultService = "com.willdee.minions.telemetry"
    #else
        public static let defaultService = "com.willdee.minions"
    #endif

    public let service: String

    public init(service: String = KeychainCredentialStore.defaultService) {
        self.service = service
    }

    // A Keychain call can wait on a system dialog (an unsigned rebuild asks again for access):
    // run it on the global executor, never the caller's actor (UAT 23 Nov: the app's main thread
    // froze behind a Keychain prompt).
    @concurrent public func set(_ secret: Secret, for key: CredentialKey) async throws {
        try setNow(secret, for: key)
    }

    @concurrent public func secret(for key: CredentialKey) async throws -> Secret? { try secretNow(for: key) }

    @concurrent public func remove(_ key: CredentialKey) async throws { try removeNow(key) }

    @concurrent public func keys() async throws -> [CredentialKey] { try keysNow() }

    func setNow(_ secret: Secret, for key: CredentialKey) throws {
        let query = itemQuery(for: key)
        let update: [CFString: Any] = [
            kSecValueData: secret.bytes,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        switch status {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var add = query
            add[kSecValueData] = secret.bytes
            add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            try check(SecItemAdd(add as CFDictionary, nil), .store)
        default:
            throw KeychainError(operation: .store, status: status)
        }
    }

    func secretNow(for key: CredentialKey) throws -> Secret? {
        var query = itemQuery(for: key)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status, .read)
        guard let data = result as? Data else {
            throw KeychainError(operation: .read, status: errSecDecode)
        }
        return Secret(bytes: data)
    }

    func removeNow(_ key: CredentialKey) throws {
        let status = SecItemDelete(itemQuery(for: key) as CFDictionary)
        if status == errSecItemNotFound { return }
        try check(status, .remove)
    }

    func keysNow() throws -> [CredentialKey] {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrSynchronizable: kCFBooleanFalse as Any,
            kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        try check(status, .list)
        let items = result as? [[CFString: Any]] ?? []
        // Items under this service that are not valid credential names were not written by us.
        let names = items.compactMap { $0[kSecAttrAccount] as? String }
        return names.compactMap { try? CredentialKey($0) }.sorted { $0.name < $1.name }
    }

    private func itemQuery(for key: CredentialKey) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: key.name,
            kSecAttrSynchronizable: kCFBooleanFalse as Any,
        ]
    }

    private func check(_ status: OSStatus, _ operation: KeychainError.Operation) throws {
        guard status == errSecSuccess else {
            throw KeychainError(operation: operation, status: status)
        }
    }
}

/// A failed Keychain call. It carries the operation and the OSStatus only, never the secret or
/// the key name.
public struct KeychainError: Error, Sendable, Equatable, CustomStringConvertible {
    public enum Operation: String, Sendable, Equatable {
        case store
        case read
        case remove
        case list
    }

    public let operation: Operation
    public let status: OSStatus

    public init(operation: Operation, status: OSStatus) {
        self.operation = operation
        self.status = status
    }

    public var description: String {
        "Keychain \(operation.rawValue) failed (OSStatus \(status))"
    }
}
