import Foundation

// p8-exits slice C (ST-005, D-053, D-054): the app-managed exit. One container from the combined
// exit image (`sandbox/exit/`) runs WireGuard (wireproxy), Tor, or both; the app starts it and
// hands its loopback SOCKS5 addresses to the egress proxy. App-wide (user, 23 Nov), like Minions.

/// What the managed exit container runs. Raw values are stored in settings: add, never rename.
public enum ManagedExitMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// WireGuard only: every web request goes through the VPN.
    case vpn
    /// Tor only, for `.onion` sites; ordinary sites stay direct.
    case tor
    /// The VPN for ordinary sites; Tor connects to its network directly.
    case vpnAndTor
    /// The VPN for ordinary sites; Tor connects through the VPN (Tor over VPN).
    case torOverVPN

    public var id: String { rawValue }

    /// `MINIONS_EXIT_MODE` for the image's supervisor (`sandbox/exit/minions-exit`).
    public var containerMode: String {
        switch self {
        case .vpn: "vpn"
        case .tor: "tor"
        case .vpnAndTor: "vpn,tor"
        case .torOverVPN: "vpn+tor"
        }
    }

    public var usesVPN: Bool { self != .tor }
    public var usesTor: Bool { self != .vpn }

    public var title: String {
        switch self {
        case .vpn: "VPN"
        case .tor: "Tor (onion sites only)"
        case .vpnAndTor: "VPN, and Tor for onion sites"
        case .torOverVPN: "VPN, and Tor over the VPN"
        }
    }
}

/// The loopback SOCKS5 addresses of a running managed exit.
public struct ManagedExitEndpoints: Equatable, Sendable {
    public var vpn: SocksEndpoint?
    public var tor: SocksEndpoint?

    public init(vpn: SocksEndpoint? = nil, tor: SocksEndpoint? = nil) {
        self.vpn = vpn
        self.tor = tor
    }

    /// What the proxy uses for ordinary sites: the VPN when there is one, else direct.
    public var clearnetExit: EgressExit { vpn.map(EgressExit.vpn) ?? .direct }
}

public enum WireGuardConfigError: Error, Equatable, Sendable, LocalizedError {
    case tooLarge
    case notText
    case badLine(Int)
    case badSection(String)
    case missing(String)
    case badKey(String)
    case badValue(String)

    public var errorDescription: String? {
        switch self {
        case .tooLarge: "the file is too large for a WireGuard config (over 16 KB)"
        case .notText: "the file isn't text"
        case .badLine(let line): "line \(line) isn't a section or a “Key = value” line"
        case .badSection(let name): "“[\(name.prefix(32))]” isn't a WireGuard section"
        case .missing(let what): "it has no \(what)"
        case .badKey(let name): "its \(name) isn't a WireGuard key"
        case .badValue(let name): "its \(name) can't be read"
        }
    }
}

/// A wg-quick file, checked at the boundary when the user imports it. The entry program in the
/// image validates it again and re-renders every value; this check gives the user an early,
/// readable answer and a summary that never shows a key. Held as a `Secret` once imported.
public struct WireGuardConfig: Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    public static let maximumBytes = 16 << 10
    /// wg-quick keys that configure only the host interface: wireproxy drops them.
    static let hostOnlyKeys: Set<String> = [
        "postup", "postdown", "preup", "predown", "table", "saveconfig", "fwmark", "listenport",
    ]
    static let interfaceKeys: Set<String> = ["privatekey", "address", "dns", "mtu"]
    static let peerKeys: Set<String> = [
        "publickey", "presharedkey", "allowedips", "endpoint", "persistentkeepalive",
    ]

    public struct Summary: Equatable, Sendable, Codable, CustomStringConvertible {
        public var endpoint: String
        public var addresses: [String]
        public var peers: Int
        public var ignoredKeys: [String]

        public init(endpoint: String, addresses: [String], peers: Int, ignoredKeys: [String]) {
            self.endpoint = endpoint
            self.addresses = addresses
            self.peers = peers
            self.ignoredKeys = ignoredKeys
        }

        public var description: String {
            let peers = peers == 1 ? "" : " (\(peers) peers)"
            return "Server \(endpoint)\(peers), address \(addresses.joined(separator: ", "))"
        }
    }

    public let summary: Summary
    private let text: String

    /// The file as the image expects it (`MINIONS_WG_CONFIG_B64`).
    public var base64: String { Data(text.utf8).base64EncodedString() }

    public init(data: Data) throws(WireGuardConfigError) {
        guard data.count <= Self.maximumBytes else { throw .tooLarge }
        guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else { throw .notText }
        try self.init(text: text)
    }

    public init(text: String) throws(WireGuardConfigError) {
        guard text.utf8.count <= Self.maximumBytes else { throw .tooLarge }
        var section: String?
        var privateKey: String?
        var addresses: [String] = []
        var peers: [(publicKey: String?, endpoint: String?)] = []
        var ignored: [String] = []
        for (index, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("[") {
                guard line.hasSuffix("]") else { throw .badLine(index + 1) }
                let name = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                switch name.lowercased() {
                case "interface": section = "interface"
                case "peer":
                    section = "peer"
                    peers.append((nil, nil))
                default: throw .badSection(name)
                }
                continue
            }
            guard let equals = line.firstIndex(of: "="), let current = section else {
                throw .badLine(index + 1)
            }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            let lower = key.lowercased()
            if Self.hostOnlyKeys.contains(lower) {
                ignored.append(key)
                continue
            }
            let known = current == "interface" ? Self.interfaceKeys : Self.peerKeys
            guard known.contains(lower) else { throw .badLine(index + 1) }
            switch lower {
            case "privatekey":
                guard Self.isKey(value) else { throw .badKey("PrivateKey") }
                privateKey = value
            case "address":
                addresses += value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            case "publickey":
                guard Self.isKey(value) else { throw .badKey("PublicKey") }
                peers[peers.count - 1].publicKey = value
            case "presharedkey":
                guard Self.isKey(value) else { throw .badKey("PresharedKey") }
            case "endpoint":
                guard Self.isEndpoint(value) else { throw .badValue("Endpoint") }
                peers[peers.count - 1].endpoint = value
            default: break
            }
        }
        guard privateKey != nil else { throw .missing("[Interface] PrivateKey") }
        guard !addresses.isEmpty, addresses.allSatisfy({ !$0.isEmpty && $0.count <= 64 }) else {
            throw .missing("[Interface] Address")
        }
        guard !peers.isEmpty else { throw .missing("[Peer]") }
        guard peers.allSatisfy({ $0.publicKey != nil }) else { throw .missing("[Peer] PublicKey") }
        guard let endpoint = peers.compactMap(\.endpoint).first, peers.allSatisfy({ $0.endpoint != nil })
        else { throw .missing("[Peer] Endpoint") }
        self.text = text
        self.summary = Summary(
            endpoint: endpoint,
            addresses: addresses,
            peers: peers.count,
            ignoredKeys: ignored
        )
    }

    static func isKey(_ value: String) -> Bool {
        value.count == 44 && Data(base64Encoded: value)?.count == 32
    }

    /// `host:port` or `[v6]:port`, a DNS-name-shaped or literal host, port 1–65535.
    static func isEndpoint(_ value: String) -> Bool {
        guard let colon = value.lastIndex(of: ":"), let port = Int(value[value.index(after: colon)...]),
            (1...65_535).contains(port)
        else { return false }
        var host = String(value[..<colon])
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
            return IPAddress(host) != nil
        }
        guard (1...253).contains(host.count) else { return false }
        return host.unicodeScalars.allSatisfy {
            ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || $0 == "." || $0 == "-"
        } && !host.hasPrefix("-") && !host.hasPrefix(".")
    }

    public var description: String { "WireGuardConfig(\(summary))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["summary": summary]) }
}

extension EgressExit {
    /// A managed exit that is chosen but not (yet) carrying traffic: everything is refused.
    public var isClosed: Bool { self == .closed }
}

// MARK: - VPN sources (D-055)

/// Where the managed exit's WireGuard config comes from. Raw values are stored: add, never rename.
public enum VPNSource: String, Codable, CaseIterable, Identifiable, Sendable {
    /// A wg-quick file the user imported (Mullvad, Proton, a self-hosted server, …).
    case wireGuardFile
    /// A Private Internet Access account: PIA has no downloadable configs, so the exit signs in,
    /// registers a fresh key for the chosen region and builds the config itself, each start.
    case pia

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .wireGuardFile: "WireGuard config file"
        case .pia: "Private Internet Access account"
        }
    }
}

/// One PIA WireGuard region, from `minions-pia-wg regions` (untrusted output: bounded, checked).
public struct PIARegion: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var country: String
    public var name: String

    public init(id: String, country: String, name: String) {
        self.id = id
        self.country = country
        self.name = name
    }

    /// Region ids are short slugs (`aus_melbourne`, `nz`); anything else is dropped.
    public static func isValidID(_ id: String) -> Bool {
        (1...64).contains(id.count)
            && id.unicodeScalars.allSatisfy {
                $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-")
            }
    }

    /// `id<TAB>country<TAB>name` lines; at most 500 regions, names clipped, sorted by name.
    public static func parseList(_ data: Data) -> [PIARegion] {
        let text = String(decoding: data.prefix(256 << 10), as: UTF8.self)
        var seen = Set<String>()
        var regions: [PIARegion] = []
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard parts.count == 3, isValidID(parts[0]), !parts[2].isEmpty, seen.insert(parts[0]).inserted
            else { continue }
            let clean = { (s: String) in
                String(s.unicodeScalars.filter { $0.properties.generalCategory != .control }.prefix(80))
            }
            regions.append(PIARegion(id: parts[0], country: clean(parts[1]), name: clean(parts[2])))
            if regions.count == 500 { break }
        }
        return regions.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

public enum PIACredentialError: Error, Equatable, Sendable, LocalizedError {
    case empty, tooLong, badCharacter

    public var errorDescription: String? {
        switch self {
        case .empty: "Enter both the PIA username and password."
        case .tooLong: "The PIA username or password is too long."
        case .badCharacter: "The PIA username or password contains a line break or control character."
        }
    }

    /// Checked before saving: the adapter reads them as two lines, so no line breaks.
    public static func check(user: String, password: String) throws(PIACredentialError) {
        guard !user.isEmpty, !password.isEmpty else { throw .empty }
        guard user.utf8.count <= 128, password.utf8.count <= 256 else { throw .tooLong }
        for value in [user, password]
        where value.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
            throw .badCharacter
        }
    }
}

/// What the managed exit's WireGuard client starts from. Never printed with its secrets.
public enum VPNCredentials: Sendable, CustomStringConvertible {
    case config(WireGuardConfig)
    case pia(user: Secret, password: Secret, region: String)

    public var description: String {
        switch self {
        case .config(let config): "WireGuard config (\(config.summary))"
        case .pia(_, _, let region): "PIA account, region \(region)"
        }
    }
}
