import Foundation
import MinionsEngine

/// The app-wide web switch and search choice (ST-004, D-031, D-033), kept across launches. Off by
/// default: a task still needs its own Web grant, and the controller enforces both.
public struct WebSettings: Codable, Equatable, Sendable {
    public enum SearchKind: String, Codable, CaseIterable, Identifiable, Sendable {
        case duckDuckGo, managedSearXNG, ownSearXNG

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .duckDuckGo: "DuckDuckGo"
            case .managedSearXNG: "MLX-Minions SearXNG"
            case .ownSearXNG: "Your SearXNG"
            }
        }

        public var detail: String {
            switch self {
            case .duckDuckGo: "Searches DuckDuckGo through the app's web proxy. No key needed."
            case .managedSearXNG:
                "Runs MLX-Minions' own SearXNG in a container on this Mac (127.0.0.1 only), started on the first search. Needs Apple Container."
            case .ownSearXNG:
                "Uses a SearXNG you run yourself, at the address below. Its JSON format must be enabled."
            }
        }
    }

    public enum Search: Codable, Equatable, Sendable {
        case duckDuckGo
        case managedSearXNG
        case ownSearXNG(String)

        public var kind: SearchKind {
            switch self {
            case .duckDuckGo: .duckDuckGo
            case .managedSearXNG: .managedSearXNG
            case .ownSearXNG: .ownSearXNG
            }
        }
    }

    public var enabled: Bool
    public var search: Search
    /// The address last typed for "Your SearXNG", kept while another choice is picked.
    public var lastAddress: String
    /// p8-exits (ST-005, D-050): the address of the user's own SOCKS5 exit ("127.0.0.1:1080").
    /// Optional, so settings saved before it decode unchanged.
    public var exitSocks: String?
    /// p8-exits slice C (D-054): which exit, app-wide. Nil in settings saved before it: then an
    /// `exitSocks` means the user's own SOCKS5 exit.
    public var exitKind: ExitKind?
    /// The managed exit's mode (default VPN).
    public var managedMode: ManagedExitMode?
    /// What the imported WireGuard config looks like, for display. The config itself is in the
    /// Keychain (`WebSettings.wireGuardCredential`), never here.
    public var wireGuardSummary: WireGuardConfig.Summary?
    /// D-055: where the VPN comes from (default: an imported WireGuard file).
    public var vpnSource: VPNSource?
    /// The chosen PIA region (id and name for display).
    public var piaRegion: PIARegion?
    /// Whether a PIA username and password are saved in the Keychain (never the values).
    public var piaAccountSaved: Bool?

    public enum ExitKind: String, Codable, CaseIterable, Identifiable, Sendable {
        case direct, managed, ownSocks

        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .direct: "Direct"
            case .managed: "MLX-Minions exit (VPN, Tor)"
            case .ownSocks: "Your SOCKS5 server"
            }
        }
    }

    /// The Keychain item that holds the imported wg-quick file.
    public static let wireGuardCredential = "exit.wireguard"
    /// The Keychain items that hold the PIA account (D-055).
    public static let piaUserCredential = "exit.pia.user"
    public static let piaPasswordCredential = "exit.pia.password"

    public var source: VPNSource { vpnSource ?? .wireGuardFile }

    /// Whether the chosen VPN source has what it needs to start (a file, or an account and a
    /// region). Says nothing about whether the server answers.
    public var vpnIsConfigured: Bool {
        switch source {
        case .wireGuardFile: wireGuardSummary != nil
        case .pia: piaAccountSaved == true && piaRegion != nil
        }
    }

    public var chosenExit: ExitKind { exitKind ?? (exitSocks != nil ? .ownSocks : .direct) }
    public var mode: ManagedExitMode { managedMode ?? .vpn }

    /// The exit as far as settings alone decide it. The managed exit is `.closed` here: only a
    /// running, checked container opens it (the app swaps in its addresses). An unreadable own
    /// address is closed too: a chosen exit never falls back to direct.
    public var exit: EgressExit {
        switch chosenExit {
        case .direct: .direct
        case .ownSocks: exitSocks.flatMap(SocksEndpoint.init).map(EgressExit.vpn) ?? .closed
        case .managed: .closed
        }
    }

    /// Whether ordinary sites go through a VPN (the user's SOCKS5 or the managed WireGuard).
    public var routesThroughVPN: Bool {
        switch chosenExit {
        case .direct: false
        case .ownSocks: true
        case .managed: mode.usesVPN
        }
    }

    /// What search runs as: SearXNG makes its own requests outside the app's proxy, so with a VPN
    /// exit search uses DuckDuckGo through the exit instead.
    public var effectiveSearch: Search { routesThroughVPN ? .duckDuckGo : search }

    public init(enabled: Bool = false, search: Search = .duckDuckGo) {
        self.enabled = enabled
        self.search = search
        if case .ownSearXNG(let address) = search { lastAddress = address } else { lastAddress = "" }
    }

    /// Decodes stored settings; anything unreadable is the default (off, DuckDuckGo).
    public init(stored: Data?) {
        guard let stored, let decoded = try? JSONDecoder().decode(WebSettings.self, from: stored) else {
            self.init()
            return
        }
        self = decoded
    }

    public var stored: Data { (try? JSONEncoder().encode(self)) ?? Data() }

    public mutating func setKind(_ kind: SearchKind) {
        switch kind {
        case .duckDuckGo: search = .duckDuckGo
        case .managedSearXNG: search = .managedSearXNG
        case .ownSearXNG: search = .ownSearXNG(lastAddress)
        }
    }

    public mutating func setAddress(_ address: String) {
        lastAddress = address
        if search.kind == .ownSearXNG { search = .ownSearXNG(address) }
    }
}
