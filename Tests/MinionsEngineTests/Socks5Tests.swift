import Foundation
import MinionsEngine
import Testing

// p8-exits (ST-005, D-050): the VPN exit's wire formats.
@Suite struct Socks5Tests {
    @Test func endpointsAreIPLiteralsWithAPort() {
        #expect(SocksEndpoint("127.0.0.1:1080")?.description == "127.0.0.1:1080")
        #expect(SocksEndpoint("[::1]:25344")?.description == "[::1]:25344")
        for bad in [
            "localhost:1080", "127.0.0.1", "127.0.0.1:0", "127.0.0.1:70000", "vpn.example:1080", ":1080",
        ] {
            #expect(SocksEndpoint(bad) == nil, "\(bad)")
        }
    }

    @Test func greetingAndMethodChoice() throws {
        #expect(Socks5.greeting(withPassword: false) == Data([5, 1, 0]))
        #expect(Socks5.greeting(withPassword: true) == Data([5, 2, 0, 2]))
        #expect(try Socks5.chosenMethod(Data([5, 0]), offeredPassword: false) == 0)
        #expect(try Socks5.chosenMethod(Data([5, 2]), offeredPassword: true) == 2)
        #expect(throws: SocksError.noAcceptableMethod) {
            try Socks5.chosenMethod(Data([5, 2]), offeredPassword: false)
        }
        #expect(throws: SocksError.noAcceptableMethod) {
            try Socks5.chosenMethod(Data([5, 0xFF]), offeredPassword: true)
        }
        #expect(throws: SocksError.malformed) {
            try Socks5.chosenMethod(Data([4, 0]), offeredPassword: false)
        }
    }

    @Test func passwordSubnegotiation() throws {
        #expect(try Socks5.passwordRequest(user: "ab", password: "c") == Data([1, 2, 97, 98, 1, 99]))
        #expect(throws: SocksError.credentialsTooLong) {
            try Socks5.passwordRequest(user: String(repeating: "x", count: 256), password: "p")
        }
        try Socks5.checkPasswordReply(Data([1, 0]))
        #expect(throws: SocksError.authenticationFailed) { try Socks5.checkPasswordReply(Data([1, 1])) }
    }

    @Test func connectGoesToTheCheckedLiteral() throws {
        #expect(
            Socks5.connectRequest(IPAddress("93.184.216.34")!, port: 443)
                == Data([5, 1, 0, 1, 93, 184, 216, 34, 1, 187])
        )
        let v6 = Socks5.connectRequest(IPAddress("2606:2800:220:1::1")!, port: 80)
        #expect(v6.count == 22 && v6[3] == 4 && v6.suffix(2) == Data([0, 80]))
    }

    @Test func repliesAreMeasuredOrRefused() throws {
        #expect(try Socks5.replyLength(header: Data([5, 0, 0, 1, 0])) == 10)
        #expect(try Socks5.replyLength(header: Data([5, 0, 0, 4, 0])) == 22)
        #expect(try Socks5.replyLength(header: Data([5, 0, 0, 3, 7])) == 14)
        #expect(throws: SocksError.refused(5)) { try Socks5.replyLength(header: Data([5, 5, 0, 1, 0])) }
        #expect(throws: SocksError.malformed) { try Socks5.replyLength(header: Data([5, 0, 0, 9, 0])) }
        #expect(throws: SocksError.malformed) { try Socks5.replyLength(header: Data([5, 0])) }
    }

    @Test func dnsOverTCPIsLengthPrefixed() throws {
        let frame = try DNSMessage.tcpQuery(name: "example.org", type: .a)
        let message = try DNSMessage.query(name: "example.org", type: .a)
        #expect(DNSMessage.tcpLength(frame) == message.count)
        #expect(frame.dropFirst(2) == message)
    }

    @Test func exitsRoundTrip() throws {
        let exit = EgressExit.vpn(SocksEndpoint("127.0.0.1:1080")!)
        let data = try JSONEncoder().encode(exit)
        #expect(try JSONDecoder().decode(EgressExit.self, from: data) == exit)
        #expect(exit.socks?.port == 1080 && EgressExit.direct.socks == nil)
    }
}
