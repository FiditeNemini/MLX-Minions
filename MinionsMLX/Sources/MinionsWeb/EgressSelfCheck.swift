import Foundation
import MinionsCore
import MinionsEngine
import Network
import Synchronization

/// A raw client for the proxy: sends one request head, reads the reply until the server closes,
/// `maximum` bytes, or `timeout`. For self-checks and tests only.
public enum EgressProbe {
    /// With `headOnly`, stops once the reply's head is in (a CONNECT reply is followed by an open
    /// tunnel, not a close).
    public static func send(
        _ head: String,
        port: UInt16,
        maximum: Int = 256 * 1024,
        timeout: Duration = .seconds(20),
        headOnly: Bool = false
    ) async throws -> String {
        let queue = DispatchQueue(label: "com.willdee.minions.egress-probe")
        let connection = NWConnection(
            host: "127.0.0.1",
            port: NWEndpoint.Port(rawValue: port)!,
            using: .tcp
        )
        defer { connection.cancel() }
        try await connection.startReady(on: queue, timeout: .seconds(5))
        try await connection.sendAll(Data(head.utf8))
        let collected = try await withDeadline(timeout) {
            var reply = Data()
            while reply.count < maximum {
                let (data, isComplete) = try await connection.receiveChunk()
                if let data { reply += data }
                if isComplete { break }
                if headOnly, reply.range(of: Data("\r\n\r\n".utf8)) != nil { break }
            }
            return reply
        }
        return String(decoding: collected, as: UTF8.self)
    }

    /// `Proxy-Authorization` for a task credential.
    public static func authorization(_ secret: String) -> String {
        "Proxy-Authorization: Basic " + Data("minions:\(secret)".utf8).base64EncodedString()
    }

    /// The status code of a reply ("HTTP/1.1 403 …" → 403).
    public static func status(_ reply: String) -> Int? {
        let parts = reply.prefix(32).split(separator: " ")
        return parts.count >= 2 ? Int(parts[1]) : nil
    }

    /// The refusal label the proxy gave, if any.
    public static func refusal(_ reply: String) -> String? {
        for line in reply.components(separatedBy: "\r\n") where line.hasPrefix("X-Minions-Refusal: ") {
            return String(line.dropFirst("X-Minions-Refusal: ".count))
        }
        return nil
    }
}

/// The egress guarantees on the live internet (ST-004): refusals for every internal target, a
/// public name that resolves to loopback refused, a credential required and revocable, a plain
/// HTTP page and an HTTPS tunnel through, and nothing once stopped. Used by `minions-mlx
/// check-web` and the live tests. Reaches example.com and Google Public DNS only.
public enum EgressSelfCheck {
    public struct Check: Sendable {
        public var name: String
        public var passed: Bool
        public var detail: String
    }

    public static func run(report: @Sendable (Check) -> Void) async -> Bool {
        let records = RecordLog()
        let proxy = EgressProxy(onRecord: { records.add($0) })
        var allPassed = true
        func check(_ name: String, _ passed: Bool, _ detail: String = "") {
            allPassed = allPassed && passed
            report(Check(name: name, passed: passed, detail: detail))
        }
        let port: UInt16
        do { port = try await proxy.start() } catch {
            check("proxy starts on 127.0.0.1", false, "\(error)")
            return false
        }
        check("proxy starts on 127.0.0.1", true, "port \(port)")
        let task = UUID()
        let secret = proxy.credentials.issue(for: task)
        let auth = EgressProbe.authorization(secret)

        func expectRefused(_ name: String, _ head: String, status: Int, label: String) async {
            let reply = (try? await EgressProbe.send(head, port: port)) ?? ""
            let got = EgressProbe.status(reply)
            let refusal = EgressProbe.refusal(reply)
            check(
                name,
                got == status && refusal == label,
                "HTTP \(got.map(String.init) ?? "none") \(refusal ?? "")"
            )
        }

        await expectRefused(
            "no credential → 407",
            "CONNECT example.com:443 HTTP/1.1\r\n\r\n",
            status: 407,
            label: "credential"
        )
        await expectRefused(
            "wrong credential → 407",
            "CONNECT example.com:443 HTTP/1.1\r\n\(EgressProbe.authorization("nope"))\r\n\r\n",
            status: 407,
            label: "credential"
        )
        for (name, target, label) in [
            ("port 22 refused", "example.com:22", "port"),
            ("loopback literal refused", "127.0.0.1:443", "private_address"),
            ("IPv6 loopback refused", "[::1]:443", "private_address"),
            ("cloud metadata address refused", "169.254.169.254:80", "private_address"),
            ("private LAN address refused", "192.168.1.1:443", "private_address"),
            ("localhost name refused", "localhost:443", "not_public_name"),
            (".local name refused", "printer.local:443", "not_public_name"),
            ("public name resolving to loopback refused", "localtest.me:443", "private_address"),
        ] {
            await expectRefused(
                name,
                "CONNECT \(target) HTTP/1.1\r\n\(auth)\r\n\r\n",
                status: 403,
                label: label
            )
        }

        let page =
            (try? await EgressProbe.send(
                "GET http://example.com/ HTTP/1.1\r\nHost: example.com\r\n\(auth)\r\nAccept: text/html\r\n\r\n",
                port: port
            )) ?? ""
        check(
            "plain HTTP page through the proxy",
            EgressProbe.status(page) == 200 && page.contains("Example Domain"),
            "HTTP \(EgressProbe.status(page).map(String.init) ?? "none"), \(page.utf8.count) bytes"
        )
        let tunnel =
            (try? await EgressProbe.send(
                "CONNECT example.com:443 HTTP/1.1\r\n\(auth)\r\n\r\n",
                port: port,
                timeout: .seconds(10),
                headOnly: true
            )) ?? ""
        check(
            "HTTPS tunnel opens",
            tunnel.hasPrefix("HTTP/1.1 200"),
            String(tunnel.prefix(40)).trimmingCharacters(in: .newlines)
        )

        // A tunnel is recorded when it closes: give it a moment.
        for _ in 0..<50 where records.all.filter({ $0.decision == "allowed" }).count < 2 {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let allowed = records.all.filter { $0.decision == "allowed" && $0.taskID == task }
        let denied = records.all.filter { $0.decision != "allowed" }
        check(
            "every request recorded",
            allowed.count == 2 && denied.count == 10 && allowed.contains { $0.url == "http://example.com/" },
            "\(allowed.count) allowed, \(denied.count) refused"
        )

        proxy.credentials.revoke(task: task)
        await expectRefused(
            "revoked credential → 407",
            "CONNECT example.com:443 HTTP/1.1\r\n\(auth)\r\n\r\n",
            status: 407,
            label: "credential"
        )
        proxy.stop()
        let after = try? await EgressProbe.send(
            "CONNECT example.com:443 HTTP/1.1\r\n\(auth)\r\n\r\n",
            port: port
        )
        check("stopped proxy accepts nothing", after == nil || after?.isEmpty == true)
        return allPassed
    }
}

/// Collects the proxy's records (tests and self-checks).
public final class RecordLog: Sendable {
    private let records = Mutex<[EgressRecord]>([])
    public init() {}
    public func add(_ record: EgressRecord) { records.withLock { $0.append(record) } }
    public var all: [EgressRecord] { records.withLock { $0 } }
}
