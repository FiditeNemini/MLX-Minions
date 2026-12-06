import Foundation
import MinionsEngine
import Testing

// p8-exits slice D (ST-005, D-056): onion sites through Tor, behind the content guard (Minions'
// docs/EGRESS_EXITS.md "Illegal-material guard"): checksum-valid v3 names, plain-HTTP GET only,
// text types only, 5 MiB, images and data: URIs stripped before the model.
@Suite struct OnionGuardTests {
    /// The Tor Project's onion service (a real, checksum-valid v3 address).
    static let torProject = "2gzyxa5ihm7nsggfxnu52rck2vv4rvmdlkiu3zzui5du4xyclen53wid.onion"

    @Test func onlyChecksumValidV3NamesAreOnionAddresses() {
        #expect(OnionAddress(Self.torProject) != nil)
        #expect(OnionAddress(Self.torProject.uppercased()) != nil)
        // One character changed: the checksum no longer matches.
        var broken = Array(Self.torProject)
        broken[10] = broken[10] == "a" ? "b" : "a"
        #expect(OnionAddress(String(broken)) == nil)
        #expect(OnionAddress("www." + Self.torProject) == nil)  // subdomains refused
        #expect(OnionAddress("expyuzz4wqqyqhjn.onion") == nil)  // v2
        #expect(OnionAddress("example.com") == nil)
        #expect(OnionAddress.isOnionHost("x.ONION"))
        #expect(!OnionAddress.isOnionHost("onion.example"))
    }

    @Test func requestsArePlainHTTPGetToPort80OnValidNames() throws {
        let ok = try OnionGuard.request(for: URL(string: "http://\(Self.torProject)/about?x=1")!)
        #expect(ok.host == Self.torProject)
        #expect(ok.target == "/about?x=1")
        #expect(ok.head.hasPrefix("GET /about?x=1 HTTP/1.1\r\nHost: \(Self.torProject)\r\n"))
        #expect(ok.head.contains("Accept-Encoding: identity\r\n"))
        #expect(ok.head.contains("Connection: close\r\n"))
        #expect(!ok.head.lowercased().contains("cookie"))
        #expect(ok.head.hasSuffix("\r\n\r\n"))
        let root = try OnionGuard.request(for: URL(string: "http://\(Self.torProject)")!)
        #expect(root.target == "/")
        #expect(!ok.tls && ok.port == 80)
        // D-058: HTTPS onion on 443, made by the fetcher; other ports refused.
        let secure = try OnionGuard.request(for: URL(string: "https://\(Self.torProject)/x")!)
        #expect(secure.tls && secure.port == 443 && secure.target == "/x")
        for (url, refusal) in [
            ("https://\(Self.torProject):8443/", OnionRefusal.port),
            ("http://\(Self.torProject):443/", .port),
            ("http://\(Self.torProject):8080/", .port),
            ("http://bad.onion/", .badName),
        ] {
            #expect(throws: refusal, "\(url)") { try OnionGuard.request(for: URL(string: url)!) }
        }
    }

    @Test func responsesMustBeIdentityEncodedTextWithinTheCap() throws {
        let html = Data("<html><body>hi</body></html>".utf8)
        let page = try OnionGuard.response(
            Data("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nSet-Cookie: a=b\r\n\r\n".utf8)
                + html
        )
        #expect(page.status == 200)
        #expect(page.body == html)
        #expect(page.headers["set-cookie"] == nil)

        let cases: [(String, Data, OnionRefusal)] = [
            ("HTTP/1.1 200 OK\r\nContent-Type: image/png\r\n\r\n", Data([0x89, 0x50]), .notText),
            ("HTTP/1.1 200 OK\r\n\r\n", html, .notText),  // no declared type
            ("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Encoding: gzip\r\n\r\n", html, .encoded),
            // Labelled text, but the bytes are a PNG.
            (
                "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n",
                Data([0x89, 0x50, 0x4E, 0x47, 0, 0, 1, 2]), .notText
            ),
            (
                "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 9999999\r\n\r\n", html,
                .tooLarge
            ),
            ("garbage", Data(), .malformed),
        ]
        for (head, body, refusal) in cases {
            #expect(throws: refusal, "\(head)") { try OnionGuard.response(Data(head.utf8) + body) }
        }
        let big = Data(repeating: 0x61, count: OnionGuard.maxBodyBytes + 1)
        #expect(throws: OnionRefusal.tooLarge) {
            try OnionGuard.response(Data("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n".utf8) + big)
        }
    }

    @Test func chunkedBodiesAreDecodedAndRedirectsStayOnOnion() throws {
        let chunked = try OnionGuard.response(
            Data(
                "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
                    .utf8
            )
        )
        #expect(String(decoding: chunked.body, as: UTF8.self) == "hello world")

        let base = URL(string: "http://\(Self.torProject)/a/b")!
        let moved = try OnionGuard.response(Data("HTTP/1.1 301 Moved\r\nLocation: /c\r\n\r\n".utf8))
        #expect(OnionGuard.redirect(moved, from: base)?.absoluteString == "http://\(Self.torProject)/c")
        let away = try OnionGuard.response(
            Data("HTTP/1.1 302 Found\r\nLocation: https://example.com/\r\n\r\n".utf8)
        )
        #expect(OnionGuard.redirect(away, from: base) == nil)
        let upgrade = try OnionGuard.response(
            Data("HTTP/1.1 301 Moved\r\nLocation: https://\(Self.torProject)/\r\n\r\n".utf8)
        )
        #expect(OnionGuard.redirect(upgrade, from: base)?.scheme == "https")
    }

    @Test func textOnlyStripsImagesScriptsAndDataURIs() {
        let html = """
            <html><head><title>Hidden &amp; Found</title><style>p{color:red}</style>
            <script>alert(1)</script></head><body>
            <h1>Heading</h1><p>First <b>para</b> with <a href="/next">a link</a>.</p>
            <img src="data:image/jpeg;base64,/9j/4AAQ"><picture><source srcset="x.webp"></picture>
            <svg><circle r="4"/></svg>
            <p>Inline data:image/png;base64,iVBORw0KGgo= and ![alt](http://x/y.png) gone.</p>
            </body></html>
            """
        let text = OnionGuard.textOnly(html: html)
        #expect(text.title == "Hidden & Found")
        #expect(text.markdown.contains("# Heading"))
        #expect(text.markdown.contains("First para with a link (/next)."))
        for gone in ["alert", "color:red", "data:", "base64", "circle", "webp", "y.png", "<"] {
            #expect(!text.markdown.contains(gone), "\(gone)")
        }
    }

    @Test func onlyACheckedOnionNameIsSentToTorByName() throws {
        let onion = try #require(OnionAddress(Self.torProject))
        let request = [UInt8](Socks5.connectRequest(onion, port: 80))
        #expect(Array(request.prefix(5)) == [5, 1, 0, 3, 62])
        #expect(String(decoding: request[5..<67], as: UTF8.self) == Self.torProject)
        #expect(Array(request.suffix(2)) == [0, 80])
    }

    @Test func plainTextLosesDataURIsAndImageLinksToo() {
        let text = OnionGuard.textOnly(plain: "a data:image/png;base64,AAAA b ![x](http://y/z.png) c")
        #expect(text == "a b c")
    }
}
