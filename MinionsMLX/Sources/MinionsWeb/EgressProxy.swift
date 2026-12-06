import Foundation
import MinionsCore
import MinionsEngine
import Network
import Synchronization
import os

// ST-004: the single way out to the web. An HTTP proxy on 127.0.0.1 (random port) that WebKit
// uses for every load of a task. For each request: a live per-task credential (else 407), then
// `EgressPolicy` (ports 80/443, a public name or literal), then the name resolved here through
// `EgressResolving` (Google Public DNS), every address checked, and the checked address dialled
// itself, so a rebinding answer cannot slip in after the check. HTTPS is tunnelled (CONNECT);
// plain HTTP is forwarded in origin form. Stopping the proxy drops every connection at once.
// Each request yields one `EgressRecord` for the audit trail. Spec: Minions' egress proxy.

/// One proxied request, for the audit trail: where, the decision, and how much. For HTTPS the
/// path is inside TLS, so only plain HTTP carries a URL.
public struct EgressRecord: Sendable, Equatable {
    public var taskID: UUID?
    public var method: String
    public var host: String
    public var port: Int
    /// `allowed`, an `EgressRefusal` label, or `connect_failed` / `timeout`.
    public var decision: String
    public var status: Int?
    public var bytesUp: Int
    public var bytesDown: Int
    public var milliseconds: Int
    public var url: String?

    /// The audit entry for this record (D-029: host, and the URL when the proxy can see it).
    public var auditDraft: AuditDraft? {
        var detail: [String: AuditValue] = [
            "via": .string("proxy"), "method": .string(method), "host": .string(String(host.prefix(255))),
            "port": .int(Int64(port)), "decision": .string(decision), "bytes_up": .int(Int64(bytesUp)),
            "bytes_down": .int(Int64(bytesDown)), "ms": .int(Int64(milliseconds)),
        ]
        if let status { detail["status"] = .int(Int64(status)) }
        if let url { detail["url"] = .string(String(url.prefix(WebURL.maxBytes))) }
        guard let checked = try? AuditDetail(detail) else { return nil }
        let outcome: AuditOutcome =
            switch decision {
            case "allowed": .ok
            case "connect_failed", "timeout": .error
            default: .denied
            }
        return AuditDraft(
            actor: .system,
            action: .webRequest,
            outcome: outcome,
            taskID: taskID,
            detail: checked
        )
    }
}

public final class EgressProxy: Sendable {
    public struct Limits: Sendable {
        public var maxConnections = 64
        public var headTimeout: Duration = .seconds(10)
        public var resolveTimeout: Duration = .seconds(8)
        public var connectTimeout: Duration = .seconds(10)
        /// A plain HTTP exchange, start to finish.
        public var exchangeTimeout: Duration = .seconds(90)
        /// An HTTPS tunnel, start to finish.
        public var tunnelTimeout: Duration = .seconds(300)
        public init() {}
    }

    private static let log = Logger(subsystem: "com.willdee.minions", category: "web")

    public let credentials: EgressCredentials
    private let resolver: any EgressResolving
    private let policy: Mutex<EgressPolicy>
    private let limits: Limits
    private let onRecord: @Sendable (EgressRecord) -> Void
    private let queue = DispatchQueue(label: "com.willdee.minions.egress")

    private struct State {
        var listener: NWListener?
        var port: UInt16?
        var open: [ObjectIdentifier: NWConnection] = [:]
        /// Which task each open connection (client and upstream side) serves, once known.
        var owner: [ObjectIdentifier: UUID] = [:]
    }

    private let state = Mutex(State())
    /// p8-exits (ST-005, D-050): direct, or everything through a VPN client's SOCKS5 server.
    private let exitChoice = Mutex(EgressExit.direct)

    public var exit: EgressExit { exitChoice.withLock { $0 } }

    /// Switches the exit. Open connections were made through the old route, so they are dropped.
    public func setExit(_ exit: EgressExit) {
        let changed = exitChoice.withLock { current in
            defer { current = exit }
            return current != exit
        }
        guard changed else { return }
        let open = state.withLock { state in
            defer {
                state.open = [:]
                state.owner = [:]
            }
            return Array(state.open.values)
        }
        for connection in open { connection.cancel() }
        Self.log.info("egress exit: \(Self.describe(exit), privacy: .public)")
    }

    static func describe(_ exit: EgressExit) -> String {
        switch exit {
        case .direct: "direct"
        case .vpn(let socks): "VPN via \(socks)"
        case .closed: "closed (managed exit not ready)"
        }
    }

    /// Proves a SOCKS5 server carries traffic: resolves dns.google through it (DNS over TCP to
    /// 8.8.8.8). Used for the user's own exit and for the managed exit's readiness check.
    public static func probe(_ socks: SocksEndpoint, timeout: Duration = .seconds(10)) async -> Bool {
        let found = try? await SocksDNSResolver(endpoint: socks, timeout: timeout).resolve("dns.google")
        return !(found ?? []).isEmpty
    }

    /// Proves a Tor client has a circuit: opens a tunnel through it to a fixed public address
    /// (1.1.1.1:443) and closes it. Tor answers a SOCKS CONNECT only once it can reach the network.
    public static func probeTor(_ socks: SocksEndpoint, timeout: Duration = .seconds(15)) async -> Bool {
        guard let target = EgressAddress("1.1.1.1") else { return false }
        let queue = DispatchQueue(label: "minions.exit.probe")
        guard
            let tunnel = try? await SocksDialer.connect(
                via: socks,
                to: target,
                port: 443,
                queue: queue,
                timeout: timeout
            )
        else { return false }
        tunnel.cancel()
        return true
    }

    /// With a VPN exit: proves the exit carries traffic by resolving dns.google through it.
    /// Direct: nothing to check.
    public func checkExit() async throws {
        if exit.isClosed { throw EgressRefusal.exitDown }
        guard let socks = exit.socks else { return }
        let found = try await SocksDNSResolver(endpoint: socks, timeout: limits.resolveTimeout).resolve(
            "dns.google"
        )
        guard !found.isEmpty else { throw EgressRefusal.noAddress }
    }

    public init(
        resolver: any EgressResolving = DoHResolver(),
        credentials: EgressCredentials = EgressCredentials(),
        localAddresses: Set<EgressAddress>? = nil,
        limits: Limits = Limits(),
        onRecord: @escaping @Sendable (EgressRecord) -> Void = { _ in }
    ) {
        self.resolver = resolver
        self.credentials = credentials
        self.policy = Mutex(
            EgressPolicy(localAddresses: localAddresses ?? EgressAddress.interfaceAddresses())
        )
        self.limits = limits
        self.onRecord = onRecord
    }

    /// The port it listens on, while running.
    public var port: UInt16? { state.withLock { $0.port } }

    /// Starts listening on 127.0.0.1 (a fresh port); returns the port. Idempotent while running.
    @discardableResult
    public func start() async throws -> UInt16 {
        if let port { return port }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.allowLocalEndpointReuse = false
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = Once(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    once.resume(listener.port.map { .success($0.rawValue) } ?? .failure(EgressIOError.failed))
                case .failed, .cancelled: once.resume(.failure(EgressIOError.failed))
                default: break
                }
            }
            listener.start(queue: queue)
        }
        state.withLock {
            $0.listener = listener
            $0.port = port
        }
        // Refresh the Mac's own addresses each start (networks change).
        policy.withLock { $0.localAddresses.formUnion(EgressAddress.interfaceAddresses()) }
        Self.log.info("egress proxy listening on 127.0.0.1:\(port, privacy: .public)")
        return port
    }

    /// Stops listening, drops every open connection and revokes every credential.
    public func stop() {
        let (listener, open) = state.withLock { state in
            defer { state = State() }
            return (state.listener, Array(state.open.values))
        }
        listener?.cancel()
        for connection in open { connection.cancel() }
        credentials.revokeAll()
        if listener != nil {
            Self.log.info("egress proxy stopped; \(open.count, privacy: .public) connection(s) dropped")
        }
    }

    // MARK: Per connection

    private func track(_ connection: NWConnection) -> Bool {
        state.withLock { state in
            guard state.listener != nil, state.open.count < limits.maxConnections else { return false }
            state.open[ObjectIdentifier(connection)] = connection
            return true
        }
    }

    private func untrack(_ connection: NWConnection) {
        state.withLock {
            $0.open.removeValue(forKey: ObjectIdentifier(connection))
            $0.owner.removeValue(forKey: ObjectIdentifier(connection))
        }
        connection.cancel()
    }

    private func own(_ connection: NWConnection, by taskID: UUID) {
        state.withLock { $0.owner[ObjectIdentifier(connection)] = taskID }
    }

    /// Revokes the task's credential and drops every connection it has open (a tunnel a browser
    /// keeps for reuse included), so nothing of the task's outlives its session. Their records
    /// are written as they close.
    public func drop(task taskID: UUID) {
        credentials.revoke(task: taskID)
        let doomed = state.withLock { state in
            state.owner.compactMap { $0.value == taskID ? state.open[$0.key] : nil }
        }
        for connection in doomed { connection.cancel() }
    }

    private func accept(_ client: NWConnection) {
        guard track(client) else {
            client.cancel()
            return
        }
        Task { [self] in
            defer { untrack(client) }
            do {
                try await client.startReady(on: queue, timeout: limits.connectTimeout)
                try await handle(client)
            } catch {
                // The client went away or timed out before a request: nothing to record.
            }
        }
    }

    private func handle(_ client: NWConnection) async throws {
        let started = ContinuousClock.now
        let (head, rest) = try await withDeadline(limits.headTimeout) { try await Self.readHead(client) }

        var record = EgressRecord(
            taskID: nil,
            method: "?",
            host: "",
            port: 0,
            decision: EgressRefusal.badRequest.rawValue,
            status: nil,
            bytesUp: 0,
            bytesDown: 0,
            milliseconds: 0,
            url: nil
        )
        func finish(_ decision: String) {
            record.decision = decision
            record.milliseconds = Int((ContinuousClock.now - started).timeInterval * 1000)
            onRecord(record)
        }

        guard let head, let request = try? ProxyRequest.parse(head) else {
            try? await client.sendAll(Self.response(400, "Bad Request", refusal: .badRequest))
            finish(EgressRefusal.badRequest.rawValue)
            return
        }
        record.method = request.method.rawValue
        record.host = request.host
        record.port = request.port
        if request.method != .connect {
            record.url =
                "http://\(request.host)\(request.port == 80 ? "" : ":\(request.port)")\(request.target)"
        }
        guard let taskID = credentials.taskID(for: request.credential) else {
            try? await client.sendAll(
                Self.response(407, "Proxy Authentication Required", refusal: .credential)
            )
            finish(EgressRefusal.credential.rawValue)
            return
        }
        record.taskID = taskID
        own(client, by: taskID)

        let addresses: [EgressAddress]
        switch try await destination(request) {
        case .failure(let refusal):
            try? await client.sendAll(Self.response(403, "Forbidden", refusal: refusal))
            finish(refusal.rawValue)
            return
        case .success(let checked): addresses = checked
        }

        guard let upstream = await dial(addresses, port: request.port) else {
            try? await client.sendAll(Self.response(502, "Bad Gateway", refusal: nil))
            finish("connect_failed")
            return
        }
        guard track(upstream) else {
            upstream.cancel()
            finish("connect_failed")
            return
        }
        defer { untrack(upstream) }
        own(upstream, by: taskID)

        let first: Data
        if request.method == .connect {
            try await client.sendAll(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8))
            first = rest
            record.status = 200
        } else {
            first = request.forwardHead() + rest
        }
        let counts = Counts()
        do {
            try await withDeadline(request.method == .connect ? limits.tunnelTimeout : limits.exchangeTimeout)
            {
                try await Self.pipe(client: client, upstream: upstream, first: first, counts: counts)
            }
            if request.method != .connect { record.status = counts.status }
            record.bytesUp = counts.up
            record.bytesDown = counts.down
            finish("allowed")
        } catch {
            if request.method != .connect { record.status = counts.status }
            record.bytesUp = counts.up
            record.bytesDown = counts.down
            // A tunnel at its time limit was still allowed; a plain exchange that never ended was not.
            let timedOut = (error as? EgressIOError) == .timedOut && request.method != .connect
            finish(timedOut ? "timeout" : "allowed")
        }
    }

    /// The policy's verdict, resolving the name through Google Public DNS when needed.
    private func destination(_ request: ProxyRequest) async throws -> Result<[EgressAddress], EgressRefusal> {
        if exit.isClosed { return .failure(.exitDown) }
        let policy = policy.withLock { $0 }
        switch policy.checkDestination(host: request.host, port: request.port) {
        case .refused(let refusal): return .failure(refusal)
        case .dial(let addresses): return .success(addresses)
        case .resolve(let name):
            // With a VPN exit the lookup goes through it too (never to a resolver directly).
            let resolver: any EgressResolving =
                exit.socks.map { SocksDNSResolver(endpoint: $0, timeout: limits.resolveTimeout) } ?? resolver
            let found: [EgressAddress]
            do {
                found = try await withDeadline(limits.resolveTimeout) { try await resolver.resolve(name) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return .failure(.noAddress)
            }
            return policy.checkResolved(found)
        }
    }

    /// Dials the checked addresses in order (IPv4 first, then IPv6); the first ready one wins.
    private func dial(_ addresses: [EgressAddress], port: Int) async -> NWConnection? {
        guard let port = NWEndpoint.Port(rawValue: UInt16(port)) else { return nil }
        let ordered =
            addresses.filter { if case .v4 = $0 { true } else { false } }
            + addresses.filter { if case .v6 = $0 { true } else { false } }
        let exit = exit
        if exit.isClosed { return nil }
        if let socks = exit.socks {
            // Through the exit only: a failed tunnel is a failed request, never a direct dial.
            for address in ordered.prefix(4) {
                if let tunnel = try? await SocksDialer.connect(
                    via: socks,
                    to: address,
                    port: Int(port.rawValue),
                    queue: queue,
                    timeout: limits.connectTimeout
                ) {
                    return tunnel
                }
            }
            return nil
        }
        for address in ordered.prefix(4) {
            let parameters = NWParameters.tcp
            parameters.preferNoProxies = true
            let connection = NWConnection(host: address.endpointHost, port: port, using: parameters)
            do {
                try await connection.startReady(on: queue, timeout: limits.connectTimeout)
                return connection
            } catch {
                connection.cancel()
            }
        }
        return nil
    }

    // MARK: Wire

    /// Reads until the end of the request head (or more than the head limit); returns the head
    /// and any bytes after it.
    static func readHead(_ client: NWConnection) async throws -> (Data?, Data) {
        var buffer = Data()
        while true {
            if let length = ProxyRequest.headLength(in: buffer) {
                return (buffer.prefix(length), buffer.dropFirst(length))
            }
            if buffer.count > ProxyRequest.maxHeadBytes { return (nil, Data()) }
            let (data, isComplete) = try await client.receiveChunk(maximum: 16 * 1024)
            if let data { buffer += data }
            if isComplete && (data?.isEmpty ?? true) { return (nil, Data()) }
        }
    }

    final class Counts: Sendable {
        private let state = Mutex((up: 0, down: 0, status: Int?.none, firstLine: Data()))
        var up: Int { state.withLock { $0.up } }
        var down: Int { state.withLock { $0.down } }
        var status: Int? { state.withLock { $0.status } }
        func addUp(_ n: Int) { state.withLock { $0.up += n } }
        func addDown(_ data: Data) {
            state.withLock { state in
                state.down += data.count
                guard state.status == nil, state.firstLine.count < 64 else { return }
                state.firstLine += data.prefix(64 - state.firstLine.count)
                // "HTTP/1.1 200 ..."
                let text = String(decoding: state.firstLine, as: UTF8.self)
                let parts = text.split(separator: " ", maxSplits: 2)
                if parts.count >= 2, parts[0].hasPrefix("HTTP/"), let code = Int(parts[1]) {
                    state.status = code
                }
            }
        }
    }

    /// Copies both ways until the server side closes (it is told `Connection: close`, and a TLS
    /// server closes after the client does); then the client side is closed too. `first` goes
    /// upstream before anything else.
    static func pipe(client: NWConnection, upstream: NWConnection, first: Data, counts: Counts) async throws {
        if !first.isEmpty {
            try await upstream.sendAll(first)
            counts.addUp(first.count)
        }
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                while true {
                    let (data, isComplete) = try await client.receiveChunk()
                    if let data, !data.isEmpty {
                        try await upstream.sendAll(data)
                        counts.addUp(data.count)
                    }
                    if isComplete {
                        upstream.sendEOF()
                        return false
                    }
                }
            }
            group.addTask {
                while true {
                    let (data, isComplete) = try await upstream.receiveChunk()
                    if let data, !data.isEmpty {
                        try await client.sendAll(data)
                        counts.addDown(data)
                    }
                    if isComplete {
                        client.sendEOF()
                        return true
                    }
                }
            }
            while let serverDone = try await group.next() {
                if serverDone { break }
            }
            group.cancelAll()
        }
    }

    static func response(_ code: Int, _ reason: String, refusal: EgressRefusal?) -> Data {
        var text = "HTTP/1.1 \(code) \(reason)\r\n"
        if code == 407 { text += "Proxy-Authenticate: Basic realm=\"minions\"\r\n" }
        if let refusal { text += "X-Minions-Refusal: \(refusal.rawValue)\r\n" }
        text += "Content-Length: 0\r\nConnection: close\r\n\r\n"
        return Data(text.utf8)
    }
}
