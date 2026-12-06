import CryptoKit
import Darwin
import Foundation
import MinionsCore
import Synchronization

// ST-004: where the egress proxy lets traffic go. Pure: the proxy (MinionsMLX) resolves names
// through Google Public DNS and asks this policy before it dials, then dials the checked address
// itself, so DNS rebinding cannot swap in an internal one after the check. Spec: Minions'
// `infrastructure/egress-proxy` (ports 80/443, every resolved address public unicast, the Mac's
// own addresses refused); the code is fresh.

/// An IP address as bytes. Only strict literals parse: dotted-quad IPv4 (no octal, hex or short
/// forms) and IPv6 without a zone, with or without brackets.
public enum IPAddress: Hashable, Sendable, CustomStringConvertible {
    case v4([UInt8])
    case v6([UInt8])

    public init?(_ text: String) {
        var literal = text
        if literal.hasPrefix("[") && literal.hasSuffix("]") {
            literal = String(literal.dropFirst().dropLast())
        }
        guard !literal.isEmpty, !literal.contains("%") else { return nil }
        if let v4 = Self.strictV4(literal) {
            self = .v4(v4)
            return
        }
        // An IPv4-looking text that is not strict dotted decimal is not a literal at all.
        guard literal.contains(":") else { return nil }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, literal, &v6) == 1 {
            self = .v6(withUnsafeBytes(of: &v6) { Array($0) })
            return
        }
        return nil
    }

    /// Four decimal parts of 0-255, no leading zeros (Darwin's `inet_pton` reads `0177` as 177;
    /// a URL parser would read it as octal 127).
    static func strictV4(_ text: String) -> [UInt8]? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var out: [UInt8] = []
        for part in parts {
            guard (1...3).contains(part.count), part.allSatisfy({ $0.isASCII && $0.isNumber }),
                part == "0" || !part.hasPrefix("0"), let value = UInt8(part)
            else { return nil }
            out.append(value)
        }
        return out
    }

    public var bytes: [UInt8] {
        switch self {
        case .v4(let b), .v6(let b): b
        }
    }

    public var description: String {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let family = if case .v4 = self { AF_INET } else { AF_INET6 }
        let ok = bytes.withUnsafeBytes { raw in
            inet_ntop(family, raw.baseAddress, &buffer, socklen_t(buffer.count)) != nil
        }
        guard ok else { return "?" }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Whether the first `bits` bits equal those of `prefix` (same family).
    func isIn(_ prefix: [UInt8], _ bits: Int) -> Bool {
        let own = bytes
        guard own.count == prefix.count else { return false }
        var remaining = bits
        for index in own.indices where remaining > 0 {
            let take = min(8, remaining)
            let mask = UInt8(truncatingIfNeeded: 0xFF << (8 - take))
            if own[index] & mask != prefix[index] & mask { return false }
            remaining -= take
        }
        return true
    }
}

/// Why the proxy refused a destination: a fixed label for the audit trail and the agent, never
/// the address itself.
public enum EgressRefusal: String, Error, Equatable, Sendable {
    case port
    case notPublicName = "not_public_name"
    case privateAddress = "private_address"
    case noAddress = "no_address"
    case credential
    case badRequest = "bad_request"
    /// The chosen managed exit isn't carrying traffic (D-054): refused, never sent direct.
    case exitDown = "exit_down"
}

/// What to do with a destination before any DNS.
public enum EgressDestination: Equatable, Sendable {
    /// Resolve this (normalised) name through Google Public DNS, then `checkResolved`.
    case resolve(String)
    /// An address literal that already passed: dial it.
    case dial([IPAddress])
    case refused(EgressRefusal)
}

public struct EgressPolicy: Sendable {
    public static let allowedPorts: Set<Int> = [80, 443]

    /// The Mac's own interface addresses: refused even when public, so nothing reaches a service
    /// on this Mac through the proxy.
    public var localAddresses: Set<IPAddress>

    public init(localAddresses: Set<IPAddress> = []) {
        self.localAddresses = localAddresses
    }

    /// IPv4 ranges that are never dialled (RFC 6890 special-purpose, private, shared, loopback,
    /// link-local and cloud metadata, documentation, benchmarking, 6to4 relay, multicast, reserved).
    static let deniedV4: [([UInt8], Int)] = [
        ([0, 0, 0, 0], 8), ([10, 0, 0, 0], 8), ([100, 64, 0, 0], 10), ([127, 0, 0, 0], 8),
        ([169, 254, 0, 0], 16), ([172, 16, 0, 0], 12), ([192, 0, 0, 0], 24), ([192, 0, 2, 0], 24),
        ([192, 88, 99, 0], 24), ([192, 168, 0, 0], 16), ([198, 18, 0, 0], 15), ([198, 51, 100, 0], 24),
        ([203, 0, 113, 0], 24), ([224, 0, 0, 0], 4), ([240, 0, 0, 0], 4),
    ]

    /// IPv6 is allowed only inside global unicast `2000::/3`, and not in these: the IETF protocol
    /// block (Teredo, benchmarking, ORCHID), documentation (both prefixes) and 6to4. Everything
    /// outside `2000::/3` (loopback, unspecified, IPv4-mapped and -compatible, NAT64, ULA,
    /// link-local, multicast) is refused by that rule.
    static let deniedV6: [([UInt8], Int)] = [
        (v6Prefix([0x20, 0x01, 0x00, 0x00]), 23), (v6Prefix([0x20, 0x01, 0x0D, 0xB8]), 32),
        (v6Prefix([0x20, 0x02]), 16), (v6Prefix([0x3F, 0xFF]), 20),
    ]

    private static func v6Prefix(_ head: [UInt8]) -> [UInt8] {
        head + [UInt8](repeating: 0, count: 16 - head.count)
    }

    public func isPublic(_ address: IPAddress) -> Bool {
        if localAddresses.contains(address) { return false }
        switch address {
        case .v4:
            return !Self.deniedV4.contains { address.isIn($0.0, $0.1) }
        case .v6:
            guard address.isIn(Self.v6Prefix([0x20]), 3) else { return false }
            return !Self.deniedV6.contains { address.isIn($0.0, $0.1) }
        }
    }

    /// Port, then either the literal address's verdict or the name to resolve. Names must be
    /// ordinary DNS names with at least two labels and a non-numeric top label; local, internal
    /// and onion names are refused without being looked up.
    public func checkDestination(host: String, port: Int) -> EgressDestination {
        guard Self.allowedPorts.contains(port) else { return .refused(.port) }
        if let literal = IPAddress(host) {
            return isPublic(literal) ? .dial([literal]) : .refused(.privateAddress)
        }
        guard let name = Self.publicName(host) else { return .refused(.notPublicName) }
        return .resolve(name)
    }

    /// Every resolved address must be public: one private answer among public ones refuses the
    /// name (a rebinding attempt), and no answer at all is a refusal too.
    public func checkResolved(_ addresses: [IPAddress]) -> Result<[IPAddress], EgressRefusal> {
        guard !addresses.isEmpty else { return .failure(.noAddress) }
        guard addresses.allSatisfy(isPublic) else { return .failure(.privateAddress) }
        return .success(addresses)
    }

    static let localSuffixes = [
        "localhost", "local", "internal", "home.arpa", "onion", "lan", "intranet", "corp",
    ]

    /// The lower-cased name without a trailing dot, or nil when it is not a public DNS name.
    static func publicName(_ host: String) -> String? {
        var name = host.lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        guard !name.isEmpty, name.utf8.count <= 253 else { return nil }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return nil }
        for label in labels {
            let bytes = Array(label.utf8)
            guard (1...63).contains(bytes.count), bytes.first != UInt8(ascii: "-"),
                bytes.last != UInt8(ascii: "-"),
                bytes.allSatisfy({ isLetterOrDigit($0) || $0 == UInt8(ascii: "-") })
            else { return nil }
        }
        let top = labels[labels.count - 1]
        guard !top.allSatisfy(\.isNumber), !top.hasPrefix("0x") else { return nil }
        guard !localSuffixes.contains(where: { name == $0 || name.hasSuffix("." + $0) }) else { return nil }
        return name
    }

    private static func isLetterOrDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }
}

/// The proxy's live credentials: one per task with a web session, 128 random bits as 32 hex
/// digits, sent by WebKit as the proxy password. Only its SHA-256 is kept, so a lookup does not
/// compare the secret itself. Issuing again replaces the task's earlier credential.
public final class EgressCredentials: Sendable {
    private struct Table {
        var byDigest: [Data: UUID] = [:]
        var digestOf: [UUID: Data] = [:]
    }

    private let table = Mutex(Table())

    public init() {}

    public func issue(for taskID: UUID) -> String {
        var generator = SystemRandomNumberGenerator()
        let secret = (0..<16).map { _ in
            String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator))
        }
        .joined()
        let digest = Self.digest(secret)
        table.withLock { table in
            if let old = table.digestOf[taskID] { table.byDigest[old] = nil }
            table.digestOf[taskID] = digest
            table.byDigest[digest] = taskID
        }
        return secret
    }

    public func taskID(for secret: String?) -> UUID? {
        guard let secret, !secret.isEmpty, secret.utf8.count <= 128 else { return nil }
        let digest = Self.digest(secret)
        return table.withLock { $0.byDigest[digest] }
    }

    public func revoke(task taskID: UUID) {
        table.withLock { table in
            if let digest = table.digestOf.removeValue(forKey: taskID) { table.byDigest[digest] = nil }
        }
    }

    public func revokeAll() {
        table.withLock { $0 = Table() }
    }

    private static func digest(_ secret: String) -> Data {
        Data(SHA256.hash(data: Data(secret.utf8)))
    }
}
