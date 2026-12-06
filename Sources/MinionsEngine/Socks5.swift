import Foundation

// p8-exits (ST-005, D-050): the egress proxy's optional exit. With a VPN exit the proxy reaches
// the internet only through a SOCKS5 server the VPN client runs on this Mac (a WireGuard client
// such as wireproxy, or a provider's SOCKS5 proxy). Names are resolved THROUGH the exit (DNS over
// TCP to Google Public DNS), the usual address policy is applied to every answer, and the exit is
// asked to connect to the checked IP literal — so the SSRF policy is the same as with no exit,
// and DNS rebinding can't swap the target. There is no path from a failed exit to a direct dial.
// This file is the pure part: configuration and the SOCKS5 / DNS-over-TCP wire formats.

/// Where the exit's SOCKS5 server listens: an IP literal and a port (no name lookup for it).
public struct SocksEndpoint: Hashable, Sendable, Codable, CustomStringConvertible {
    public var host: String
    public var port: UInt16

    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let colon = trimmed.lastIndex(of: ":"),
            let port = UInt16(trimmed[trimmed.index(after: colon)...]),
            port > 0
        else { return nil }
        let host = String(trimmed[..<colon])
        guard IPAddress(host) != nil else { return nil }
        self.host = host.hasPrefix("[") ? String(host.dropFirst().dropLast()) : host
        self.port = port
    }

    public var address: IPAddress { IPAddress(host)! }

    public var description: String {
        if case .v6 = address { return "[\(host)]:\(port)" }
        return "\(host):\(port)"
    }
}

/// The proxy's clearnet exit, app-wide.
public enum EgressExit: Hashable, Sendable, Codable {
    /// The proxy dials destinations itself (the default).
    case direct
    /// Everything — lookups and connections — goes through this SOCKS5 server; nothing direct.
    case vpn(SocksEndpoint)
    /// A managed exit is chosen but isn't carrying traffic (starting, stopped, failed): every
    /// request is refused. Never a silent fall back to direct (D-054).
    case closed

    public var socks: SocksEndpoint? {
        if case .vpn(let endpoint) = self { return endpoint }
        return nil
    }
}

public enum SocksError: Error, Equatable, Sendable, LocalizedError {
    case malformed
    case noAcceptableMethod
    case authenticationFailed
    case credentialsTooLong
    /// The server's reply code (RFC 1928 §6), e.g. 5 = connection refused.
    case refused(UInt8)

    public var errorDescription: String? {
        switch self {
        case .malformed: "the VPN exit sent a malformed SOCKS5 reply"
        case .noAcceptableMethod: "the VPN exit wants a sign-in method this app doesn't offer"
        case .authenticationFailed: "the VPN exit refused the user name and password"
        case .credentialsTooLong: "the VPN exit's user name or password is over 255 bytes"
        case .refused(let code): "the VPN exit refused the connection (SOCKS5 reply \(code))"
        }
    }
}

/// SOCKS5 (RFC 1928) with optional user/password (RFC 1929), CONNECT to an IP literal only.
public enum Socks5 {
    /// Offers no authentication, plus user/password when credentials are given.
    public static func greeting(withPassword: Bool) -> Data {
        withPassword ? Data([5, 2, 0, 2]) : Data([5, 1, 0])
    }

    /// The method the server chose: 0 (none) or 2 (user/password).
    public static func chosenMethod(_ reply: Data, offeredPassword: Bool) throws(SocksError) -> UInt8 {
        let bytes = [UInt8](reply)
        guard bytes.count == 2, bytes[0] == 5 else { throw .malformed }
        switch bytes[1] {
        case 0: return 0
        case 2 where offeredPassword: return 2
        default: throw .noAcceptableMethod
        }
    }

    public static func passwordRequest(user: String, password: String) throws(SocksError) -> Data {
        let (u, p) = (Array(user.utf8), Array(password.utf8))
        guard (1...255).contains(u.count), (1...255).contains(p.count) else { throw .credentialsTooLong }
        return Data([1, UInt8(u.count)] + u + [UInt8(p.count)] + p)
    }

    public static func checkPasswordReply(_ reply: Data) throws(SocksError) {
        let bytes = [UInt8](reply)
        guard bytes.count == 2, bytes[0] == 1 else { throw .malformed }
        guard bytes[1] == 0 else { throw .authenticationFailed }
    }

    /// CONNECT to an address literal (never a name: the proxy has already checked the address).
    public static func connectRequest(_ address: IPAddress, port: Int) -> Data {
        let portBytes: [UInt8] = [UInt8((port >> 8) & 0xFF), UInt8(port & 0xFF)]
        switch address {
        case .v4(let b): return Data([5, 1, 0, 1] + b + portBytes)
        case .v6(let b): return Data([5, 1, 0, 4] + b + portBytes)
        }
    }

    /// D-056: CONNECT to a checked v3 onion name, for Tor to reach (never resolved here). Only an
    /// `OnionAddress` can be sent by name, so no other name ever leaves through this path.
    public static func connectRequest(_ onion: OnionAddress, port: Int) -> Data {
        let name = Array(onion.host.utf8)
        let portBytes: [UInt8] = [UInt8((port >> 8) & 0xFF), UInt8(port & 0xFF)]
        return Data([5, 1, 0, 3, UInt8(name.count)] + name + portBytes)
    }

    /// The reply's first 5 bytes say how long it is; returns the full length, or throws for a
    /// refusal or a malformed header.
    public static func replyLength(header: Data) throws(SocksError) -> Int {
        let bytes = [UInt8](header)
        guard bytes.count >= 5, bytes[0] == 5, bytes[2] == 0 else { throw .malformed }
        guard bytes[1] == 0 else { throw .refused(bytes[1]) }
        switch bytes[3] {
        case 1: return 4 + 4 + 2
        case 4: return 4 + 16 + 2
        case 3: return 4 + 1 + Int(bytes[4]) + 2
        default: throw .malformed
        }
    }
}

extension DNSMessage {
    /// Google Public DNS, asked over TCP through the exit.
    public static let tcpResolver = IPAddress("8.8.8.8")!

    /// A query framed for DNS over TCP (RFC 1035 §4.2.2): two length bytes, then the message.
    public static func tcpQuery(name: String, type: DNSRecordType) throws(DNSError) -> Data {
        let message = try query(name: name, type: type)
        return Data([UInt8(message.count >> 8), UInt8(message.count & 0xFF)]) + message
    }

    /// The message length a TCP frame announces.
    public static func tcpLength(_ prefix: Data) -> Int? {
        let bytes = [UInt8](prefix)
        guard bytes.count >= 2 else { return nil }
        return Int(bytes[0]) << 8 | Int(bytes[1])
    }
}
