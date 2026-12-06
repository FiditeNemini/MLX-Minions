import Foundation
import MinionsEngine
import Network

// p8-exits slice D (ST-005, D-056): one onion page through the managed exit's Tor. The URL and the
// reply both go through `OnionGuard` (engine, pure): checked v3 name, plain-HTTP GET to port 80,
// identity-encoded text within 5 MiB, onion-only redirects, then text only. The name goes to Tor
// in the SOCKS request and is never resolved on this Mac. Nothing is written to disk; the page
// reaches the model only as guarded text, labelled by `WebTools`.

enum OnionFetcher {
    static let connectTimeout: Duration = .seconds(45)
    static let readTimeout: Duration = .seconds(60)

    static func fetch(_ start: URL, via tor: SocksEndpoint) async throws -> WebPage {
        let queue = DispatchQueue(label: "com.willdee.minions.onion")
        var url = start
        for _ in 0...OnionGuard.maxRedirects {
            let request: OnionRequest
            do { request = try OnionGuard.request(for: url) } catch { throw WebError.refused(error.rawValue) }
            guard let onion = OnionAddress(request.host) else {
                throw WebError.refused(OnionRefusal.badName.rawValue)
            }
            let tunnel: NWConnection
            do {
                tunnel = try await SocksDialer.connect(
                    via: tor,
                    toOnion: onion,
                    port: request.port,
                    queue: queue,
                    timeout: connectTimeout
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw WebError.loadFailed
            }
            // D-058: for https, TLS is made here over the Tor tunnel (through a one-shot loopback
            // relay, since Network.framework can't layer TLS on an open connection).
            let channel: NWConnection
            var relay: OnionTLSRelay?
            if request.tls {
                do {
                    let opened = try await OnionTLSRelay.open(over: tunnel, host: request.host, queue: queue)
                    relay = opened.relay
                    channel = opened.connection
                } catch {
                    tunnel.cancel()
                    throw WebError.loadFailed
                }
            } else {
                channel = tunnel
            }
            defer {
                channel.cancel()
                relay?.stop()
            }
            let raw: Data
            do {
                raw = try await withDeadline(readTimeout) {
                    try await channel.sendAll(Data(request.head.utf8))
                    return try await readAll(channel)
                }
            } catch is CancellationError {
                tunnel.cancel()
                throw CancellationError()
            } catch let refusal as OnionRefusal {
                tunnel.cancel()
                throw WebError.refused(refusal.rawValue)
            } catch {
                tunnel.cancel()
                throw (error as? EgressIOError) == .timedOut ? WebError.timedOut : WebError.loadFailed
            }
            tunnel.cancel()
            let response: OnionResponse
            do { response = try OnionGuard.response(raw) } catch { throw WebError.refused(error.rawValue) }
            if (300...399).contains(response.status) {
                guard let next = OnionGuard.redirect(response, from: url) else {
                    throw WebError.refused(OnionRefusal.redirect.rawValue)
                }
                url = next
                continue
            }
            let body = String(decoding: response.body, as: UTF8.self)
            let type = response.headers["content-type"]?.lowercased() ?? ""
            let (title, text) =
                type.contains("html")
                ? OnionGuard.textOnly(html: body) : ("", OnionGuard.textOnly(plain: body))
            if response.status >= 400, text.isEmpty { throw WebError.http(response.status) }
            let markdown = title.isEmpty || text.contains(title) ? text : "# \(title)\n\n" + text
            return WebPage(url: url, title: title, markdown: markdown, status: response.status)
        }
        throw WebError.refused(OnionRefusal.redirect.rawValue)
    }

    /// Reads until the server closes, refusing past the cap (so nothing larger is held).
    private static func readAll(_ connection: NWConnection) async throws -> Data {
        var data = Data()
        while true {
            let (chunk, done) = try await connection.receiveChunk()
            if let chunk { data.append(chunk) }
            if data.count > OnionGuard.maxResponseBytes { throw OnionRefusal.tooLarge }
            if done || chunk == nil { return data }
        }
    }
}

/// D-058: TLS to an onion service over an already-open Tor tunnel. A loopback listener (127.0.0.1,
/// any port, one connection) pipes bytes to the tunnel; a TLS connection to it carries the onion
/// name as SNI. The certificate chain isn't validated, for onion names only: a v3 onion address is
/// the service's public key and Tor authenticates it, and many onion sites self-sign (Minions'
/// slice C made the same choice). TLS 1.2+, HTTP/1.1 only. Nothing else ever uses this path.
final class OnionTLSRelay: @unchecked Sendable {
    private let listener: NWListener
    private let tunnel: NWConnection
    private var accepted: NWConnection?

    private init(listener: NWListener, tunnel: NWConnection) {
        self.listener = listener
        self.tunnel = tunnel
    }

    func stop() {
        listener.cancel()
        accepted?.cancel()
        tunnel.cancel()
    }

    static func open(over tunnel: NWConnection, host: String, queue: DispatchQueue) async throws
        -> (relay: OnionTLSRelay, connection: NWConnection)
    {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let relay = OnionTLSRelay(listener: listener, tunnel: tunnel)
        listener.newConnectionHandler = { [weak relay] incoming in
            guard let relay, relay.accepted == nil else { return incoming.cancel() }
            relay.accepted = incoming
            relay.listener.newConnectionHandler = nil
            incoming.start(queue: queue)
            Task { await pipe(from: incoming, to: tunnel) }
            Task { await pipe(from: tunnel, to: incoming) }
        }
        let port: NWEndpoint.Port = try await withCheckedThrowingContinuation { continuation in
            let once = Once(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume(listener.port.map { .success($0) } ?? .failure(EgressIOError.failed))
                case .failed, .cancelled: once.resume(.failure(EgressIOError.failed))
                default: break
                }
            }
            listener.start(queue: queue)
        }

        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_tls_server_name(options, host)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_add_tls_application_protocol(options, "http/1.1")
        sec_protocol_options_set_verify_block(options, { _, _, complete in complete(true) }, queue)
        let tlsParameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        tlsParameters.preferNoProxies = true
        let connection = NWConnection(host: "127.0.0.1", port: port, using: tlsParameters)
        do {
            try await connection.startReady(on: queue, timeout: OnionFetcher.connectTimeout)
        } catch {
            connection.cancel()
            relay.stop()
            throw error
        }
        return (relay, connection)
    }

    private static func pipe(from source: NWConnection, to sink: NWConnection) async {
        while true {
            guard let (chunk, done) = try? await source.receiveChunk() else { break }
            if let chunk, !chunk.isEmpty { try? await sink.sendAll(chunk) }
            if done { break }
        }
        sink.sendEOF()
    }
}
