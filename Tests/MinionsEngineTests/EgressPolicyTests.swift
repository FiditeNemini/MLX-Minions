import Foundation
import MinionsCore
import MinionsEngine
import Testing

// ST-004 (p5-policy): the egress proxy's pure parts. Where traffic may go (every address public
// unicast, ports 80/443), the DNS answers it trusts, the requests it accepts, and the per-task
// credentials. The proxy itself (MinionsMLX) only wires these to sockets.

private func ip(_ text: String) throws -> IPAddress { try #require(IPAddress(text)) }

@Suite struct IPAddressTests {
    @Test func parsesOnlyStrictLiterals() throws {
        #expect(IPAddress("93.184.215.14") == .v4([93, 184, 215, 14]))
        #expect(IPAddress("[2606:2800:21f:cb07:6820:80da:af6b:8b2c]") != nil)
        #expect(IPAddress("2606:4700::1111") != nil)
        // Forms a URL parser might widen to an address are not literals here; the proxy refuses
        // them as names (they never reach a resolver either).
        for loose in ["127.1", "0x7f.0.0.1", "2130706433", "0177.0.0.1", "1.2.3.4.5", "fe80::1%en0", ""] {
            #expect(IPAddress(loose) == nil, "\(loose)")
        }
        #expect(try ip("::ffff:10.0.0.1").description == "::ffff:10.0.0.1")
    }
}

@Suite struct EgressPolicyTests {
    let policy = EgressPolicy(localAddresses: [IPAddress("192.0.2.200")!, IPAddress("198.51.100.7")!])

    @Test func refusesEveryNonPublicIPv4Range() throws {
        for text in [
            "0.0.0.0", "0.1.2.3", "10.0.0.1", "10.255.255.255", "100.64.0.1", "100.127.255.254",
            "127.0.0.1", "127.255.0.1", "169.254.169.254", "172.16.0.1", "172.31.255.255",
            "192.0.0.8", "192.0.2.1", "192.88.99.1", "192.168.1.1", "198.18.0.1", "198.19.255.1",
            "198.51.100.1", "203.0.113.9", "224.0.0.251", "239.255.255.250", "240.0.0.1",
            "255.255.255.255",
        ] {
            #expect(!policy.isPublic(try ip(text)), "\(text)")
        }
        for text in [
            "93.184.215.14", "8.8.8.8", "1.1.1.1", "172.15.255.255", "172.32.0.1", "100.63.255.255",
            "100.128.0.1",
        ] {
            #expect(policy.isPublic(try ip(text)), "\(text)")
        }
    }

    @Test func allowsOnlyGlobalUnicastIPv6() throws {
        for text in [
            "::", "::1", "fe80::1", "fc00::1", "fd12:3456::1", "ff02::1", "::ffff:8.8.8.8",
            "::ffff:127.0.0.1", "64:ff9b::808:808", "2001::1", "2001:0:4136:e378::1", "2001:db8::1",
            "2001:2::1", "2001:10::1", "2002:c000:0204::1", "3fff::1", "::8.8.8.8",
        ] {
            #expect(!policy.isPublic(try ip(text)), "\(text)")
        }
        for text in ["2606:4700::1111", "2001:4860:4860::8888", "2a00:1450:4009:81f::200e"] {
            #expect(policy.isPublic(try ip(text)), "\(text)")
        }
    }

    @Test func refusesTheMacsOwnAddressesEvenWhenPublic() throws {
        let mine = EgressPolicy(localAddresses: [try ip("203.0.114.9")])
        #expect(!mine.isPublic(try ip("203.0.114.9")))
        #expect(mine.isPublic(try ip("203.0.114.10")))
    }

    @Test func checksPortAndName() {
        #expect(policy.checkDestination(host: "example.com", port: 443) == .resolve("example.com"))
        #expect(policy.checkDestination(host: "Example.COM.", port: 80) == .resolve("example.com"))
        #expect(policy.checkDestination(host: "example.com", port: 22) == .refused(.port))
        #expect(policy.checkDestination(host: "example.com", port: 8080) == .refused(.port))
        for name in [
            "localhost", "printer", "nas.local", "a.localhost", "db.internal", "x.home.arpa",
            "abc.onion", "host.docker.internal", "x..com", "-bad.com", "under_score.com",
            String(repeating: "a", count: 64) + ".com", "127.1", "2130706433", "0x7f.1",
        ] {
            #expect(policy.checkDestination(host: name, port: 443) == .refused(.notPublicName), "\(name)")
        }
        #expect(policy.checkDestination(host: "10.0.0.1", port: 443) == .refused(.privateAddress))
        #expect(policy.checkDestination(host: "[::1]", port: 443) == .refused(.privateAddress))
        #expect(
            policy.checkDestination(host: "93.184.215.14", port: 443)
                == .dial([IPAddress("93.184.215.14")!])
        )
    }

    @Test func everyResolvedAddressMustBePublic() throws {
        let good = [try ip("93.184.215.14"), try ip("2606:2800:21f:cb07:6820:80da:af6b:8b2c")]
        #expect(policy.checkResolved(good) == .success(good))
        #expect(policy.checkResolved([]) == .failure(.noAddress))
        // DNS rebinding: one private answer among public ones refuses the whole name.
        #expect(policy.checkResolved(good + [try ip("10.0.0.5")]) == .failure(.privateAddress))
        #expect(EgressRefusal.privateAddress.rawValue == "private_address")
    }
}

// MARK: - DNS

/// Builds a DNS response by hand, so the decoder is tested against bytes, not against itself.
private struct Answer {
    var name: [UInt8]
    var type: UInt16
    var data: [UInt8]
    var ttl: UInt32 = 300
}

private func labels(_ name: String) -> [UInt8] {
    var out: [UInt8] = []
    for label in name.split(separator: ".") {
        out.append(UInt8(label.utf8.count))
        out += Array(label.utf8)
    }
    return out + [0]
}

private func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
private func be32(_ v: UInt32) -> [UInt8] {
    [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
}

private func response(
    id: UInt16 = 0,
    flags: UInt16 = 0x8180,
    question: String = "example.com",
    qtype: UInt16 = 1,
    answers: [Answer]
) -> Data {
    var bytes = be16(id) + be16(flags) + be16(1) + be16(UInt16(answers.count)) + be16(0) + be16(0)
    bytes += labels(question) + be16(qtype) + be16(1)
    for a in answers {
        bytes += a.name + be16(a.type) + be16(1) + be32(a.ttl) + be16(UInt16(a.data.count)) + a.data
    }
    return Data(bytes)
}

/// A pointer to the question name, which always starts at offset 12.
private let toQuestion: [UInt8] = [0xC0, 12]

@Suite struct DNSMessageTests {
    @Test func queryIsAStandardRecursiveQuestion() throws {
        let query = try DNSMessage.query(name: "Example.com", type: .a)
        #expect(
            [UInt8](query)
                == be16(0) + be16(0x0100) + be16(1) + be16(0) + be16(0) + be16(0) + labels("example.com")
                + be16(1) + be16(1)
        )
        #expect(throws: DNSError.self) { try DNSMessage.query(name: "a..b", type: .a) }
    }

    @Test func readsAddressesOfTheAskedTypeAlongTheCNAMEChain() throws {
        let data = response(answers: [
            Answer(name: toQuestion, type: 5, data: labels("edge.example.net")),
            Answer(name: labels("edge.example.net"), type: 1, data: [93, 184, 215, 14]),
            Answer(name: labels("edge.example.net"), type: 28, data: [UInt8](repeating: 1, count: 16)),
            // Not on the chain: an injected answer for another name is ignored.
            Answer(name: labels("evil.test"), type: 1, data: [10, 0, 0, 1]),
        ])
        let addresses = try DNSMessage.addresses(in: data, name: "example.com", type: .a)
        #expect(addresses == [.v4([93, 184, 215, 14])])
    }

    @Test func nxdomainIsNoAddressAndServfailIsAnError() throws {
        #expect(
            try DNSMessage.addresses(in: response(flags: 0x8183, answers: []), name: "example.com", type: .a)
                .isEmpty
        )
        #expect(throws: DNSError.serverFailure) {
            try DNSMessage.addresses(in: response(flags: 0x8182, answers: []), name: "example.com", type: .a)
        }
    }

    @Test func refusesMalformedAndMismatchedMessages() throws {
        let a = Answer(name: toQuestion, type: 1, data: [1, 2, 3, 4])
        for (data, why) in [
            (Data([0, 0, 0x81]), "short"),
            (response(flags: 0x0100, answers: [a]), "not a response"),
            (response(flags: 0x8380, answers: [a]), "truncated"),
            (response(question: "other.com", answers: [a]), "another question"),
            (response(qtype: 28, answers: [a]), "another type"),
            (response(answers: [Answer(name: toQuestion, type: 1, data: [1, 2, 3])]), "bad A length"),
            (
                response(answers: [Answer(name: [0xC0, 0x0C + 200], type: 1, data: [1, 2, 3, 4])]),
                "pointer past the end"
            ),
            (response(answers: [Answer(name: [0xC0, 30], type: 1, data: [1, 2, 3, 4])]), "forward pointer"),
        ] {
            #expect(throws: DNSError.self, "\(why)") {
                try DNSMessage.addresses(in: data, name: "example.com", type: .a)
            }
        }
        // A pointer that points at itself must not loop.
        var looping = [UInt8](response(answers: []))
        looping[7] = 1  // one answer (ANCOUNT is bytes 6-7)
        looping += [0xC0, UInt8(looping.count)] + be16(1) + be16(1) + be32(1) + be16(4) + [1, 2, 3, 4]
        #expect(throws: DNSError.self) {
            try DNSMessage.addresses(in: Data(looping), name: "example.com", type: .a)
        }
    }

    @Test func boundsTheChainAndTheAnswerCount() throws {
        var chain: [Answer] = []
        var owner = toQuestion
        for i in 0...DNSMessage.maxCNAMEChain {
            let next = "hop\(i).example.net"
            chain.append(Answer(name: owner, type: 5, data: labels(next)))
            owner = labels(next)
        }
        chain.append(Answer(name: owner, type: 1, data: [1, 2, 3, 4]))
        #expect(throws: DNSError.self) {
            try DNSMessage.addresses(in: response(answers: chain), name: "example.com", type: .a)
        }
        let many = (0..<(DNSMessage.maxAnswers + 1)).map { i in
            Answer(name: toQuestion, type: 1, data: [1, 2, 3, UInt8(i % 250)])
        }
        #expect(throws: DNSError.self) {
            try DNSMessage.addresses(in: response(answers: many), name: "example.com", type: .a)
        }
    }
}

// MARK: - Proxy requests

private func head(_ text: String) -> Data { Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8) }

@Suite struct ProxyRequestTests {
    @Test func parsesConnectWithItsCredential() throws {
        let auth = Data("minions:abc123".utf8).base64EncodedString()
        let request = try ProxyRequest.parse(
            head(
                "CONNECT example.com:443 HTTP/1.1\nHost: example.com:443\nProxy-Authorization: Basic \(auth)\n\n"
            )
        )
        #expect(request.method == .connect)
        #expect(request.host == "example.com")
        #expect(request.port == 443)
        #expect(request.credential == "abc123")
        #expect(
            try ProxyRequest.parse(head("CONNECT [2606:4700::1111]:443 HTTP/1.1\n\n")).host
                == "[2606:4700::1111]"
        )
    }

    @Test func rewritesPlainHTTPToOriginFormWithoutProxyOrHopHeaders() throws {
        let request = try ProxyRequest.parse(
            head(
                """
                GET http://example.com/a/b?q=1 HTTP/1.1
                Host: example.com
                Proxy-Authorization: Basic eDp5
                Proxy-Connection: keep-alive
                Connection: keep-alive, X-Secret
                X-Secret: 1
                Keep-Alive: 300
                Upgrade: websocket
                Accept: text/html


                """
            )
        )
        #expect(request.method == .get)
        #expect(request.port == 80)
        #expect(request.target == "/a/b?q=1")
        let out = String(decoding: request.forwardHead(), as: UTF8.self)
        #expect(out.hasPrefix("GET /a/b?q=1 HTTP/1.1\r\nHost: example.com\r\n"))
        #expect(out.contains("Accept: text/html\r\n"))
        #expect(out.hasSuffix("Connection: close\r\n\r\n"))
        for gone in ["Proxy-", "X-Secret", "Keep-Alive", "Upgrade", "keep-alive"] {
            #expect(!out.contains(gone), "\(gone)")
        }
    }

    @Test func refusesWhatItDoesNotSpeak() {
        for (text, why) in [
            ("DELETE http://example.com/ HTTP/1.1\n\n", "method"),
            ("GET /relative HTTP/1.1\n\n", "origin-form"),
            ("GET https://example.com/ HTTP/1.1\n\n", "https without CONNECT"),
            ("GET ftp://example.com/ HTTP/1.1\n\n", "scheme"),
            ("CONNECT example.com HTTP/1.1\n\n", "no port"),
            ("CONNECT example.com:99999 HTTP/1.1\n\n", "port range"),
            ("GET http://u:p@example.com/ HTTP/1.1\n\n", "credentials in URL"),
            ("GET http://example.com/ HTTP/1.0\n\n", "version"),
            ("GET http://example.com/ HTTP/1.1\nX: a\n folded\n\n", "obs-fold"),
            (
                "POST http://example.com/ HTTP/1.1\nContent-Length: 3\nTransfer-Encoding: chunked\n\n",
                "CL and TE"
            ),
            ("POST http://example.com/ HTTP/1.1\nContent-Length: 3\nContent-Length: 4\n\n", "two lengths"),
            ("POST http://example.com/ HTTP/1.1\nTransfer-Encoding: gzip\n\n", "TE not chunked"),
            ("GET http://example.com/ HTTP/1.1\nBad Header: x\n\n", "header name"),
            ("GET http://example.com/\u{1}x HTTP/1.1\n\n", "control in target"),
        ] {
            #expect(throws: ProxyRequestError.self, "\(why)") { try ProxyRequest.parse(head(text)) }
        }
        let big =
            "GET http://example.com/ HTTP/1.1\n"
            + String(repeating: "X-A: b\n", count: ProxyRequest.maxHeaders + 1) + "\n"
        #expect(throws: ProxyRequestError.self) { try ProxyRequest.parse(head(big)) }
        #expect(throws: ProxyRequestError.self) {
            try ProxyRequest.parse(Data(repeating: 0x41, count: ProxyRequest.maxHeadBytes + 1))
        }
    }

    @Test func findsTheEndOfTheHead() {
        #expect(ProxyRequest.headLength(in: head("GET http://a.com/ HTTP/1.1\n\nBODY")) == 30)
        #expect(ProxyRequest.headLength(in: head("GET http://a.com/ HTTP/1.1\nHost: a")) == nil)
    }
}

// MARK: - Credentials

@Suite struct EgressCredentialTests {
    @Test func aCredentialNamesItsTaskUntilRevoked() {
        let table = EgressCredentials()
        let one = UUID()
        let two = UUID()
        let first = table.issue(for: one)
        let second = table.issue(for: two)
        #expect(first != second)
        #expect(first.count == 32)
        #expect(table.taskID(for: first) == one)
        #expect(table.taskID(for: second) == two)
        #expect(table.taskID(for: "nope") == nil)
        #expect(table.taskID(for: nil) == nil)
        table.revoke(task: one)
        #expect(table.taskID(for: first) == nil)
        #expect(table.taskID(for: second) == two)
        // Reissuing replaces: only the newest credential of a task is live.
        let third = table.issue(for: two)
        #expect(table.taskID(for: second) == nil)
        #expect(table.taskID(for: third) == two)
        table.revokeAll()
        #expect(table.taskID(for: third) == nil)
    }
}
