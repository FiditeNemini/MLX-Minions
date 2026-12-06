import Foundation
import MinionsCore
import MinionsEngine
import Synchronization
import Testing

@testable import MinionsWeb

// ST-004 (p5-proxy): the egress proxy on a real loopback socket, with a table resolver so nothing
// leaves the Mac. Every case here is a refusal or a credential check (forwarding needs a public
// destination, so it is in the live suite: MINIONS_LIVE_WEB=1, or `minions-mlx check-web`).

private struct TableResolver: EgressResolving {
    var table: [String: [EgressAddress]]
    func resolve(_ name: String) async throws -> [EgressAddress] {
        guard let found = table[name] else { throw DNSError.serverFailure }
        return found
    }
}

private func address(_ text: String) -> EgressAddress { EgressAddress(text)! }

private func proxy(_ records: RecordLog) -> EgressProxy {
    EgressProxy(
        resolver: TableResolver(table: [
            "rebind.example": [address("93.184.215.14"), address("10.0.0.5")],
            "empty.example": [],
            "loop.example": [address("::1")],
        ]),
        onRecord: { records.add($0) }
    )
}

@Suite(.serialized) struct EgressProxyTests {
    @Test func refusesWithoutALiveCredential() async throws {
        let records = RecordLog()
        let proxy = proxy(records)
        let port = try await proxy.start()
        defer { proxy.stop() }

        let none = try await EgressProbe.send("CONNECT example.com:443 HTTP/1.1\r\n\r\n", port: port)
        #expect(EgressProbe.status(none) == 407)
        #expect(none.contains("Proxy-Authenticate: Basic"))

        let task = UUID()
        let secret = proxy.credentials.issue(for: task)
        proxy.credentials.revoke(task: task)
        let revoked = try await EgressProbe.send(
            "CONNECT 10.0.0.1:443 HTTP/1.1\r\n\(EgressProbe.authorization(secret))\r\n\r\n",
            port: port
        )
        #expect(EgressProbe.status(revoked) == 407)
        #expect(records.all.map(\.decision) == ["credential", "credential"])
        #expect(records.all.allSatisfy { $0.taskID == nil })
    }

    @Test func refusesEveryNonPublicDestinationBeforeDialling() async throws {
        let records = RecordLog()
        let proxy = proxy(records)
        let port = try await proxy.start()
        defer { proxy.stop() }
        let task = UUID()
        let auth = EgressProbe.authorization(proxy.credentials.issue(for: task))

        for (target, label) in [
            ("example.com:22", "port"),
            ("127.0.0.1:443", "private_address"),
            ("[::1]:443", "private_address"),
            ("169.254.169.254:80", "private_address"),
            ("localhost:443", "not_public_name"),
            ("nas.local:443", "not_public_name"),
            ("rebind.example:443", "private_address"),
            ("loop.example:443", "private_address"),
            ("empty.example:443", "no_address"),
            ("unknown.example:443", "no_address"),
        ] {
            let reply = try await EgressProbe.send(
                "CONNECT \(target) HTTP/1.1\r\n\(auth)\r\n\r\n",
                port: port
            )
            #expect(EgressProbe.status(reply) == 403, "\(target)")
            #expect(EgressProbe.refusal(reply) == label, "\(target)")
        }
        // Plain HTTP to an internal host is refused the same way, and its URL is recorded.
        let http = try await EgressProbe.send(
            "GET http://169.254.169.254/latest/meta-data/ HTTP/1.1\r\nHost: x\r\n\(auth)\r\n\r\n",
            port: port
        )
        #expect(EgressProbe.status(http) == 403)
        let last = try #require(records.all.last)
        #expect(last.url == "http://169.254.169.254/latest/meta-data/")
        #expect(last.taskID == task)
        #expect(records.all.count == 11)
        #expect(records.all.allSatisfy { $0.bytesUp == 0 && $0.bytesDown == 0 })
    }

    @Test func refusesMalformedRequests() async throws {
        let records = RecordLog()
        let proxy = proxy(records)
        let port = try await proxy.start()
        defer { proxy.stop() }
        for head in [
            "GET https://example.com/ HTTP/1.1\r\n\r\n",
            "GET /relative HTTP/1.1\r\n\r\n",
            "POST http://example.com/ HTTP/1.1\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n",
        ] {
            let reply = try await EgressProbe.send(head, port: port)
            #expect(EgressProbe.status(reply) == 400, "\(head)")
        }
        #expect(records.all.map(\.decision) == Array(repeating: "bad_request", count: 3))
    }

    @Test func aRecordBecomesAnAuditDraft() throws {
        let task = UUID()
        let record = EgressRecord(
            taskID: task,
            method: "GET",
            host: "example.com",
            port: 80,
            decision: "allowed",
            status: 200,
            bytesUp: 70,
            bytesDown: 1256,
            milliseconds: 120,
            url: "http://example.com/"
        )
        let draft = try #require(record.auditDraft)
        #expect(draft.action == .webRequest)
        #expect(draft.outcome == .ok)
        #expect(draft.taskID == task)
        #expect(draft.detail.values["url"] == .string("http://example.com/"))
        #expect(draft.detail.values["host"] == .string("example.com"))
        var refused = record
        refused.decision = "private_address"
        #expect(refused.auditDraft?.outcome == .denied)
    }

    @Test func stoppingDropsTheListener() async throws {
        let proxy = proxy(RecordLog())
        let port = try await proxy.start()
        proxy.stop()
        #expect(proxy.port == nil)
        let after = try? await EgressProbe.send(
            "CONNECT example.com:443 HTTP/1.1\r\n\r\n",
            port: port,
            timeout: .seconds(3)
        )
        #expect(after == nil || after?.isEmpty == true)
    }
}

/// Reaches the internet (Google Public DNS, example.com). Opt in with MINIONS_LIVE_WEB=1.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["MINIONS_LIVE_WEB"] == "1"))
struct LiveEgressTests {
    @Test func dohResolvesAPublicNameAndRefusesWhatResolvesInternally() async throws {
        let found = try await DoHResolver().resolve("example.com")
        #expect(!found.isEmpty)
        #expect(EgressPolicy().checkResolved(found).map { _ in true } == .success(true))
        let loop = try await DoHResolver().resolve("localtest.me")
        #expect(EgressPolicy().checkResolved(loop) == .failure(.privateAddress))
    }

    @Test func selfCheckPasses() async throws {
        let checks = RecordedChecks()
        let passed = await EgressSelfCheck.run { checks.add($0) }
        #expect(passed, "\(checks.failures)")
    }
}

private final class RecordedChecks: Sendable {
    private let list = Mutex<[EgressSelfCheck.Check]>([])
    func add(_ check: EgressSelfCheck.Check) { list.withLock { $0.append(check) } }
    var failures: [String] { list.withLock { $0.filter { !$0.passed }.map { "\($0.name): \($0.detail)" } } }
}
