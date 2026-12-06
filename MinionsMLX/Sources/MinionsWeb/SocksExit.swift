import Foundation
import MinionsEngine
import Network

// p8-exits (ST-005, D-050): the proxy's VPN exit. A connection to the exit's SOCKS5 server,
// CONNECTed to a checked IP literal, stands in for a direct dial; lookups go to Google Public DNS
// over TCP through the same exit. Every failure is an error: there is no direct fallback.

enum SocksDialer {
    /// Opens a tunnel through `endpoint` to `address:port`.
    static func connect(
        via endpoint: SocksEndpoint,
        to address: EgressAddress,
        port: Int,
        credentials: (user: String, password: String)? = nil,
        queue: DispatchQueue,
        timeout: Duration
    ) async throws -> NWConnection {
        try await connect(
            via: endpoint,
            request: Socks5.connectRequest(address, port: port),
            credentials: credentials,
            queue: queue,
            timeout: timeout
        )
    }

    /// D-056: a tunnel through Tor to a checked onion name (Tor resolves it; nothing here does).
    static func connect(
        via endpoint: SocksEndpoint,
        toOnion onion: OnionAddress,
        port: Int,
        queue: DispatchQueue,
        timeout: Duration
    ) async throws -> NWConnection {
        try await connect(
            via: endpoint,
            request: Socks5.connectRequest(onion, port: port),
            credentials: nil,
            queue: queue,
            timeout: timeout
        )
    }

    private static func connect(
        via endpoint: SocksEndpoint,
        request: Data,
        credentials: (user: String, password: String)?,
        queue: DispatchQueue,
        timeout: Duration
    ) async throws -> NWConnection {
        guard let socksPort = NWEndpoint.Port(rawValue: endpoint.port) else { throw SocksError.malformed }
        let parameters = NWParameters.tcp
        parameters.preferNoProxies = true
        let connection = NWConnection(host: endpoint.address.endpointHost, port: socksPort, using: parameters)
        do {
            try await connection.startReady(on: queue, timeout: timeout)
            try await withDeadline(timeout) {
                try await connection.sendAll(Socks5.greeting(withPassword: credentials != nil))
                let method = try Socks5.chosenMethod(
                    try await connection.receiveExactly(2),
                    offeredPassword: credentials != nil
                )
                if method == 2, let credentials {
                    try await connection.sendAll(
                        try Socks5.passwordRequest(user: credentials.user, password: credentials.password)
                    )
                    try Socks5.checkPasswordReply(try await connection.receiveExactly(2))
                }
                try await connection.sendAll(request)
                let header = try await connection.receiveExactly(5)
                let length = try Socks5.replyLength(header: header)
                _ = try await connection.receiveExactly(length - 5)
            }
            return connection
        } catch {
            connection.cancel()
            throw error
        }
    }
}

/// Resolves through the exit: A and AAAA from Google Public DNS over TCP, each over its own tunnel.
struct SocksDNSResolver: EgressResolving {
    let endpoint: SocksEndpoint
    let timeout: Duration
    let queue = DispatchQueue(label: "com.willdee.minions.egress.dns")

    func resolve(_ name: String) async throws -> [EgressAddress] {
        var found: [EgressAddress] = []
        var failure: Error?
        for type in [DNSRecordType.a, .aaaa] {
            do {
                found += try await query(name, type)
            } catch {
                failure = error
            }
        }
        if found.isEmpty, let failure { throw failure }
        return found
    }

    private func query(_ name: String, _ type: DNSRecordType) async throws -> [EgressAddress] {
        let tunnel = try await SocksDialer.connect(
            via: endpoint,
            to: DNSMessage.tcpResolver,
            port: 53,
            queue: queue,
            timeout: timeout
        )
        defer { tunnel.cancel() }
        return try await withDeadline(timeout) {
            try await tunnel.sendAll(try DNSMessage.tcpQuery(name: name, type: type))
            guard let length = DNSMessage.tcpLength(try await tunnel.receiveExactly(2)), length > 0 else {
                throw SocksError.malformed
            }
            return try DNSMessage.addresses(
                in: try await tunnel.receiveExactly(length),
                name: name,
                type: type
            )
        }
    }
}

extension NWConnection {
    /// Exactly `count` bytes, or an error if the peer closes first.
    func receiveExactly(_ count: Int) async throws -> Data {
        var data = Data()
        while data.count < count {
            let (chunk, complete) = try await receiveChunk(maximum: count - data.count)
            if let chunk { data += chunk }
            if complete && data.count < count { throw EgressIOError.failed }
        }
        return data
    }
}
