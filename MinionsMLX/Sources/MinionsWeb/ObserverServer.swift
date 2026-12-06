import Foundation
import MinionsCore
import MinionsEngine
import Network
import Synchronization
import os

/// p7-observer slice 1 (OB-002, D-052): serves the observer on 127.0.0.1 only. It reads the status
/// outbox (content-free events) into a board and streams changes to signed-in viewers with
/// Server-Sent Events. Requests go through `ObserverRoutes` (host check, viewer code, policy).
public final class ObserverServer: Sendable {
    public static let maxViewers = 16
    static let headTimeout: Duration = .seconds(10)
    static let pingInterval: Duration = .seconds(20)
    private static let log = Logger(subsystem: "com.willdee.minions", category: "observer")

    public let access: ObserverAccess
    private let status: any StatusOutbox
    private let recordings: (any ObserverRecordingStore)?
    private let queue = DispatchQueue(label: "com.willdee.minions.observer")

    private struct State {
        var listener: NWListener?
        var port: UInt16?
        var board = ObserverBoard()
        var viewers: [UUID: AsyncStream<Data>.Continuation] = [:]
        var feed: Task<Void, Never>?
        var replays: [ObserverReplay] = []
        /// D-057: this Mac's LAN names while LAN access is on (empty: loopback only).
        var lanHosts: Set<String> = []
        /// D-061: agent names viewers may see (empty: names off).
        var names: [UUID: String] = [:]
        /// p7-themes: the themes viewers may pick, and the one preselected.
        var themes: [ObserverTheme] = []
        var defaultTheme = ""
    }

    private let state = Mutex(State())

    public init(
        status: any StatusOutbox,
        recordings: (any ObserverRecordingStore)? = nil,
        access: ObserverAccess = ObserverAccess()
    ) {
        self.status = status
        self.recordings = recordings
        self.access = access
    }

    /// Reads the shared recordings and their events again (after the user changes them).
    public func reloadRecordings() async throws {
        guard let recordings else { return }
        let list = try await recordings.recordings()
        var events: [StatusEvent] = []
        if let earliest = list.map(\.from).min() {
            var after: UInt64 = 0
            while true {
                let page = try await status.events(after: after, limit: 1000)
                events += page.filter { $0.timestamp >= earliest }
                guard let last = page.last, page.count == 1000 else { break }
                after = last.sequence
            }
        }
        let names = state.withLock { $0.names }
        let replays = list.map { ObserverReplay($0, events: events, names: names) }
        state.withLock { $0.replays = replays }
    }

    /// p7-themes: the themes offered to viewers; `preselected` is the app's own (a viewer's own
    /// choice, kept in their browser, still wins).
    public func setThemes(_ themes: [ObserverTheme], preselected: String) {
        state.withLock { s in
            s.themes = themes
            s.defaultTheme = preselected
        }
    }

    /// D-061: the agent names viewers see (empty hides them). Open viewers get a fresh snapshot,
    /// so a rename or switching names off shows at once; shared recordings are rebuilt.
    public func setAgentNames(_ names: [UUID: String]) async {
        let (changed, snapshot, viewers) = state.withLock { s in
            let changed = s.names != names
            s.names = names
            s.board.names = names
            return (changed, s.board.snapshot, Array(s.viewers.values))
        }
        guard changed else { return }
        let frame = ObserverRoutes.event("snapshot", snapshot)
        for viewer in viewers { viewer.yield(frame) }
        try? await reloadRecordings()
    }

    public var port: UInt16? { state.withLock { $0.port } }
    public var viewerCount: Int { state.withLock { $0.viewers.count } }
    public var url: URL? { port.flatMap { URL(string: "http://127.0.0.1:\($0)/") } }
    /// D-057: the addresses other devices on the network can use (empty unless LAN access is on).
    public var lanURLs: [URL] {
        let (port, hosts) = state.withLock { ($0.port, $0.lanHosts) }
        guard let port else { return [] }
        return hosts.sorted { ($0.hasSuffix(".local") ? 0 : 1, $0) < ($1.hasSuffix(".local") ? 0 : 1, $1) }
            .compactMap { URL(string: "http://\($0):\(port)/") }
    }

    /// This Mac's private IPv4 addresses on its network interfaces (`en*`: Wi-Fi, Ethernet; not
    /// Apple Container's bridge or VPN tunnels), and its Bonjour `.local` name.
    static func lanNames() -> Set<String> {
        var names: Set<String> = []
        var head: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&head) == 0, let first = head {
            defer { freeifaddrs(head) }
            var cursor: UnsafeMutablePointer<ifaddrs>? = first
            while let entry = cursor {
                defer { cursor = entry.pointee.ifa_next }
                let name = String(cString: entry.pointee.ifa_name)
                let up = (entry.pointee.ifa_flags & UInt32(IFF_UP)) != 0
                guard name.hasPrefix("en"), up, let address = entry.pointee.ifa_addr,
                    Int32(address.pointee.sa_family) == AF_INET
                else { continue }
                let b = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { v4 in
                    var raw = v4.pointee.sin_addr
                    return withUnsafeBytes(of: &raw) { Array($0) }
                }
                let isPrivate =
                    b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168)
                if isPrivate { names.insert(b.map(String.init).joined(separator: ".")) }
            }
        }
        let host = ProcessInfo.processInfo.hostName.lowercased()
        if host.hasSuffix(".local"), host.count <= 253,
            host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") })
        {
            names.insert(host)
        }
        return names
    }

    /// Starts on 127.0.0.1 (`preferredPort` if free, else any); returns the port. With `lan`
    /// (D-057, opt-in) it listens on every interface and also answers this Mac's LAN names.
    @discardableResult
    public func start(preferredPort: UInt16? = nil, lan: Bool = false) async throws -> UInt16 {
        if let port { return port }
        let lanHosts = lan ? Self.lanNames() : []
        state.withLock { $0.lanHosts = lanHosts }
        try await loadBoard()
        try await reloadRecordings()
        let port: UInt16
        do {
            port = try await listen(
                on: preferredPort.flatMap { NWEndpoint.Port(rawValue: $0) } ?? .any,
                lan: lan
            )
        } catch  where preferredPort != nil {
            port = try await listen(on: .any, lan: lan)
        }
        let after = state.withLock { $0.board.sequence }
        let feed = Task { [weak self] in
            guard let self else { return }
            await self.follow(after: after)
        }
        state.withLock {
            $0.port = port
            $0.feed = feed
        }
        Self.log.info(
            "observer listening on \(lan ? "all interfaces (LAN on)" : "127.0.0.1", privacy: .public):\(port, privacy: .public)"
        )
        return port
    }

    public func stop() {
        let (listener, viewers, feed) = state.withLock { s in
            defer {
                s.listener = nil
                s.port = nil
                s.viewers = [:]
                s.feed = nil
                s.lanHosts = []
            }
            return (s.listener, Array(s.viewers.values), s.feed)
        }
        feed?.cancel()
        for viewer in viewers { viewer.finish() }
        listener?.cancel()
        if listener != nil { Self.log.info("observer stopped") }
    }

    /// A new viewer code: every viewer is signed out and open feeds end now.
    @discardableResult
    public func newCode() -> String {
        let code = access.rotate()
        let viewers = state.withLock { s in
            defer { s.viewers = [:] }
            return Array(s.viewers.values)
        }
        for viewer in viewers { viewer.finish() }
        return code
    }

    // MARK: Board

    private func loadBoard() async throws {
        var after: UInt64 = 0
        var board = ObserverBoard()
        board.names = state.withLock { $0.names }
        while true {
            let page = try await status.events(after: after, limit: 1000)
            for event in page { board.apply(event) }
            guard let last = page.last, page.count == 1000 else { break }
            after = last.sequence
        }
        state.withLock { s in
            board.names = s.names  // names set while loading win
            s.board = board
        }
    }

    private func follow(after: UInt64) async {
        do {
            for try await event in status.subscribe(after: after) {
                let (card, viewers) = state.withLock { s in (s.board.apply(event), Array(s.viewers.values)) }
                guard let card else { continue }
                let frame = ObserverRoutes.event("card", card)
                for viewer in viewers { viewer.yield(frame) }
            }
        } catch {
            if !Task.isCancelled {
                Self.log.error("observer feed stopped: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: Listener

    private func listen(on port: NWEndpoint.Port, lan: Bool) async throws -> UInt16 {
        let parameters = NWParameters.tcp
        let listener: NWListener
        if lan {
            listener = try NWListener(using: parameters, on: port)
        } else {
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
            listener = try NWListener(using: parameters)
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            connection.start(queue: self.queue)
            Task { await self.serve(connection) }
        }
        let bound: UInt16 = try await withCheckedThrowingContinuation { continuation in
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
        state.withLock { $0.listener = listener }
        return bound
    }

    private func serve(_ connection: NWConnection) async {
        defer { connection.cancel() }
        guard let port else { return }
        let routes = ObserverRoutes(
            access: access,
            port: port,
            lanHosts: state.withLock { $0.lanHosts },
            snapshot: { [weak self] in self?.state.withLock { $0.board.snapshot } ?? ObserverBoard().snapshot
            },
            replays: { [weak self] in self?.state.withLock { $0.replays } ?? [] },
            themes: state.withLock { $0.themes },
            defaultTheme: state.withLock { $0.defaultTheme }
        )
        do {
            guard
                var request = try await withDeadline(
                    Self.headTimeout,
                    { try await Self.readRequest(connection) }
                )
            else {
                try? await connection.sendAll(
                    ObserverRoutes.respond(
                        400,
                        "Bad Request",
                        type: "text/plain; charset=utf-8",
                        "Bad request."
                    ).wire
                )
                return
            }
            request.body = request.body.prefix(ObserverRequest.maxBodyBytes)
            let response = routes.handle(request)
            try await connection.sendAll(response.wire)
            if response.streams { try await stream(to: connection) }
        } catch {
            // The viewer went away or was too slow: nothing to report.
        }
    }

    /// Reads the head (bounded) and a small body.
    static func readRequest(_ connection: NWConnection) async throws -> ObserverRequest? {
        var data = Data()
        let marker = Data("\r\n\r\n".utf8)
        while data.range(of: marker) == nil {
            guard data.count <= ObserverRequest.maxHeadBytes else { return nil }
            let (chunk, complete) = try await connection.receiveChunk(maximum: 4096)
            if let chunk { data += chunk }
            if complete && data.range(of: marker) == nil { return nil }
        }
        let end = data.range(of: marker)!
        guard var request = ObserverRequest.parse(head: data[..<end.lowerBound]) else { return nil }
        var body = Data(data[end.upperBound...])
        let wanted = min(request.contentLength ?? 0, ObserverRequest.maxBodyBytes)
        while body.count < wanted {
            let (chunk, complete) = try await connection.receiveChunk(maximum: wanted - body.count)
            if let chunk { body += chunk }
            if complete { break }
        }
        request.body = body
        return request
    }

    private func stream(to connection: NWConnection) async throws {
        let id = UUID()
        let (frames, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(256))
        let admitted = state.withLock { s -> Bool in
            guard s.viewers.count < Self.maxViewers else { return false }
            s.viewers[id] = continuation
            continuation.yield(ObserverRoutes.event("snapshot", s.board.snapshot))
            return true
        }
        guard admitted else { return }
        defer { _ = state.withLock { $0.viewers.removeValue(forKey: id) } }
        let pinger = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pingInterval)
                continuation.yield(ObserverRoutes.event("ping", ["at": Date()]))
            }
        }
        defer { pinger.cancel() }
        // A viewer signed out by a new code stops receiving at once (its stream is finished).
        for await frame in frames { try await connection.sendAll(frame) }
    }
}
