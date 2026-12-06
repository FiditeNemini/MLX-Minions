import Foundation
import MinionsCore
import MinionsEngine
import Network
import Synchronization
import Testing

@testable import MinionsWeb

// p8-exits (ST-005, D-050): the proxy's VPN exit against an in-process SOCKS5 server that plays
// both Google Public DNS (over TCP) and the destination, so nothing leaves the Mac.

/// The direct resolver must never be asked while the exit is on.
private final class TrapResolver: EgressResolving {
    let calls = Mutex(0)
    func resolve(_ name: String) async throws -> [EgressAddress] {
        calls.withLock { $0 += 1 }
        throw DNSError.serverFailure
    }
}

/// A SOCKS5 server: CONNECTs to 8.8.8.8:53 answer DNS from `table`; any other CONNECT gets a
/// small HTTP page. It records every CONNECT target.
private final class FakeSocksExit: Sendable {
    let table: [String: [UInt8]]
    let targets = Mutex<[String]>([])
    private let listener: NWListener
    private let queue = DispatchQueue(label: "fake-socks")

    init(table: [String: [UInt8]]) throws {
        self.table = table
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [self] connection in
            connection.start(queue: queue)
            Task { try? await self.serve(connection) }
        }
        listener.start(queue: queue)
        for _ in 0..<100 {
            if let port = listener.port?.rawValue, port != 0 { return port }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw EgressIOError.failed
    }

    func stop() { listener.cancel() }
    var listenerPort: UInt16 { listener.port?.rawValue ?? 0 }

    private func serve(_ c: NWConnection) async throws {
        defer { c.cancel() }
        let greeting = try await c.receiveExactly(2)
        _ = try await c.receiveExactly(Int(greeting[1]))
        try await c.sendAll(Data([5, 0]))
        let head = try await c.receiveExactly(4)
        let addressLength = head[3] == 1 ? 4 : 16
        let address = [UInt8](try await c.receiveExactly(addressLength))
        let portBytes = [UInt8](try await c.receiveExactly(2))
        let port = Int(portBytes[0]) << 8 | Int(portBytes[1])
        let text = addressLength == 4 ? address.map(String.init).joined(separator: ".") : "v6"
        targets.withLock { $0.append("\(text):\(port)") }
        try await c.sendAll(Data([5, 0, 0, 1, 0, 0, 0, 0, 0, 0]))
        if text == "8.8.8.8" && port == 53 {
            let length = DNSMessage.tcpLength(try await c.receiveExactly(2))!
            let query = [UInt8](try await c.receiveExactly(length))
            let reply = answer(query)
            try await c.sendAll(Data([UInt8(reply.count >> 8), UInt8(reply.count & 0xFF)] + reply))
        } else {
            _ = try await c.receiveChunk()
            try await c.sendAll(
                Data("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello".utf8)
            )
        }
    }

    /// A reply to an A query from the table (AAAA and unknown names: no answers).
    private func answer(_ query: [UInt8]) -> [UInt8] {
        var name: [String] = []
        var i = 12
        while query[i] != 0 {
            let n = Int(query[i])
            name.append(String(decoding: query[(i + 1)...(i + n)], as: UTF8.self))
            i += n + 1
        }
        let questionEnd = i + 5
        let type = Int(query[i + 1]) << 8 | Int(query[i + 2])
        let ip = type == 1 ? table[name.joined(separator: ".")] : nil
        var out = [query[0], query[1], 0x81, 0x80, 0, 1, 0, ip == nil ? 0 : 1, 0, 0, 0, 0]
        out += query[12..<questionEnd]
        if let ip { out += [0xC0, 0x0C, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4] + ip }
        return out
    }
}

@Suite(.serialized) struct SocksExitTests {
    private func setUp(_ table: [String: [UInt8]]) async throws -> (
        EgressProxy, UInt16, FakeSocksExit, TrapResolver
    ) {
        let exit = try FakeSocksExit(table: table)
        let socksPort = try await exit.start()
        let trap = TrapResolver()
        let proxy = EgressProxy(resolver: trap)
        proxy.setExit(.vpn(SocksEndpoint("127.0.0.1:\(socksPort)")!))
        return (proxy, try await proxy.start(), exit, trap)
    }

    @Test func pagesAndLookupsGoThroughTheExitToTheCheckedAddress() async throws {
        let (proxy, port, exit, trap) = try await setUp(["example.org": [93, 184, 215, 14]])
        defer {
            proxy.stop()
            exit.stop()
        }
        let auth = EgressProbe.authorization(proxy.credentials.issue(for: UUID()))
        let reply = try await EgressProbe.send(
            "GET http://example.org/ HTTP/1.1\r\nHost: example.org\r\n\(auth)\r\n\r\n",
            port: port
        )
        #expect(EgressProbe.status(reply) == 200)
        #expect(reply.hasSuffix("hello"))
        let targets = exit.targets.withLock { $0 }
        #expect(targets.filter { $0 == "8.8.8.8:53" }.count == 2)  // A and AAAA
        #expect(targets.last == "93.184.215.14:80")
        #expect(trap.calls.withLock { $0 } == 0)
        // dns.google isn't in this table: no answer, so the health check fails.
        await #expect(throws: (any Error).self) { try await proxy.checkExit() }
    }

    @Test func theAddressPolicyStillAppliesToAnswersFromTheExit() async throws {
        let (proxy, port, exit, _) = try await setUp(["rebind.example": [10, 0, 0, 5]])
        defer {
            proxy.stop()
            exit.stop()
        }
        let auth = EgressProbe.authorization(proxy.credentials.issue(for: UUID()))
        let reply = try await EgressProbe.send(
            "CONNECT rebind.example:443 HTTP/1.1\r\n\(auth)\r\n\r\n",
            port: port
        )
        #expect(EgressProbe.status(reply) == 403)
        #expect(EgressProbe.refusal(reply) == "private_address")
        #expect(!exit.targets.withLock { $0 }.contains { $0.hasPrefix("10.0.0.5") })
    }

    @Test func aDownExitFailsClosed() async throws {
        let (proxy, port, exit, trap) = try await setUp([:])
        exit.stop()
        try await Task.sleep(for: .milliseconds(100))
        defer { proxy.stop() }
        let auth = EgressProbe.authorization(proxy.credentials.issue(for: UUID()))
        let named = try await EgressProbe.send(
            "CONNECT example.org:443 HTTP/1.1\r\n\(auth)\r\n\r\n",
            port: port
        )
        #expect(EgressProbe.status(named) == 403)
        #expect(EgressProbe.refusal(named) == "no_address")
        let literal = try await EgressProbe.send(
            "GET http://93.184.215.14/ HTTP/1.1\r\nHost: x\r\n\(auth)\r\n\r\n",
            port: port
        )
        #expect(EgressProbe.status(literal) == 502)
        #expect(trap.calls.withLock { $0 } == 0)
        await #expect(throws: (any Error).self) { try await proxy.checkExit() }
    }

    @Test func theExitHealthCheckResolvesThroughIt() async throws {
        let (proxy, _, exit, _) = try await setUp(["dns.google": [8, 8, 4, 4]])
        defer {
            proxy.stop()
            exit.stop()
        }
        try await proxy.checkExit()
        #expect(exit.targets.withLock { $0 }.allSatisfy { $0 == "8.8.8.8:53" })
        proxy.setExit(.direct)
        #expect(proxy.exit == .direct)
    }

    // D-054: a managed exit that isn't ready refuses everything; nothing is looked up or dialled.
    @Test func aClosedExitRefusesEverythingWithoutLookingUp() async throws {
        let (proxy, port, exit, trap) = try await setUp(["dns.google": [8, 8, 4, 4]])
        defer {
            proxy.stop()
            exit.stop()
        }
        proxy.setExit(.closed)
        let auth = EgressProbe.authorization(proxy.credentials.issue(for: UUID()))
        for request in [
            "CONNECT example.org:443 HTTP/1.1\r\n\(auth)\r\n\r\n",
            "GET http://93.184.215.14/ HTTP/1.1\r\nHost: x\r\n\(auth)\r\n\r\n",
        ] {
            let reply = try await EgressProbe.send(request, port: port)
            #expect(EgressProbe.status(reply) == 403)
            #expect(EgressProbe.refusal(reply) == "exit_down")
        }
        #expect(exit.targets.withLock { $0 }.isEmpty)
        #expect(trap.calls.withLock { $0 } == 0)
        await #expect(throws: (any Error).self) { try await proxy.checkExit() }
        #expect(await EgressProxy.probe(SocksEndpoint("127.0.0.1:\(exit.listenerPort)")!))
    }
}
