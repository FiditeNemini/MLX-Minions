import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Network
import Synchronization
import Testing

@testable import MinionsWeb

// ST-004 (p5-webkit): pages are loaded by WebKit through the egress proxy only. Offline here:
// the extractor on fixed HTML, DuckDuckGo's result links, and that WebKit cannot reach this Mac
// around the proxy. Live (MINIONS_LIVE_WEB=1, outside the command sandbox): a real page and a
// real search.

private struct NoDNS: EgressResolving {
    func resolve(_ name: String) async throws -> [EgressAddress] { throw DNSError.serverFailure }
}

/// A TCP server on 127.0.0.1 that counts the connections it gets (it must get none).
private final class Trap: Sendable {
    let listener: NWListener
    private let hits = Mutex(0)
    var count: Int { hits.withLock { $0 } }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [self] connection in
            self.hits.withLock { $0 += 1 }
            connection.cancel()
        }
        return try await withCheckedThrowingContinuation { continuation in
            let once = Once(continuation)
            listener.stateUpdateHandler = { [listener] state in
                if case .ready = state { once.resume(.success(listener.port!.rawValue)) }
                if case .failed(let error) = state { once.resume(.failure(error)) }
            }
            listener.start(queue: DispatchQueue(label: "trap"))
        }
    }
}

@Suite(.serialized) struct WebKitReaderTests {
    @Test func extractsReadableMarkdownFromTheMainContent() async throws {
        let html = """
            <html><head><title>Rust Programming Language</title><style>p{color:red}</style></head>
            <body><nav><a href="/menu">Menu item</a></nav>
            <main><h1>Rust</h1><p>A language empowering <b>everyone</b> to build
            <a href="/learn">reliable</a> software.</p>
            <ul><li>Fast</li><li>Safe</li></ul><script>var secret = "hidden";</script>
            <table><tr><th>Year</th><th>Event</th></tr><tr><td>2015</td><td>1.0</td></tr></table>
            <pre>fn main() {}</pre></main><footer>Footer text</footer></body></html>
            """
        let page = try await PageLoader.read(html: html, baseURL: URL(string: "https://www.rust-lang.org/")!)
        #expect(page.title == "Rust Programming Language")
        #expect(page.markdown.contains("# Rust"))
        #expect(
            page.markdown.contains(
                "A language empowering everyone to build [reliable](https://www.rust-lang.org/learn) software."
            )
        )
        #expect(page.markdown.contains("- Fast\n- Safe"))
        #expect(page.markdown.contains("| Year | Event |"))
        #expect(page.markdown.contains("| 2015 | 1.0 |"))
        #expect(page.markdown.contains("```\nfn main() {}\n```"))
        for gone in ["Menu item", "Footer text", "hidden", "color:red"] {
            #expect(!page.markdown.contains(gone), "\(gone)")
        }
    }

    @Test func duckDuckGoLinksAreUnwrappedAndAdsDropped() {
        #expect(
            DuckDuckGo.target(of: "//duckduckgo.com/l/?uddg=https%3A%2F%2Fwww.rust-lang.org%2F&rut=abc")
                == URL(string: "https://www.rust-lang.org/")
        )
        #expect(
            DuckDuckGo.target(of: "https://en.wikipedia.org/wiki/Rust")
                == URL(string: "https://en.wikipedia.org/wiki/Rust")
        )
        #expect(DuckDuckGo.target(of: "https://duckduckgo.com/y.js?ad_domain=x") == nil)
        #expect(DuckDuckGo.target(of: "//duckduckgo.com/l/?uddg=javascript%3Aalert(1)") == nil)
        #expect(DuckDuckGo.target(of: "") == nil)
        let url = DuckDuckGo.searchURL(for: try! WebQuery("rust & cargo"))
        #expect(url.absoluteString == "https://html.duckduckgo.com/html/?q=rust%20%26%20cargo")
    }

    @Test func webKitCannotReachThisMacAroundTheProxy() async throws {
        let trap = try Trap()
        let port = try await trap.start()
        defer { trap.listener.cancel() }
        let stores = try MinionsStores.inMemory()
        let fetcher = WebKitFetcher(resolver: NoDNS())
        defer { fetcher.proxy.stop() }
        let task = UUID()
        let session = try await fetcher.openSession(taskID: task, audit: stores.audit)

        // A literal on this Mac, on a port the proxy does not allow: refused by the proxy.
        await #expect(throws: WebError.refused("port")) {
            try await session.fetch(try WebURL("http://127.0.0.1:\(port)/"))
        }
        // A private address on an allowed port: refused by the proxy, not dialled.
        await #expect(throws: WebError.refused("private_address")) {
            try await session.fetch(try WebURL("http://10.0.0.1/"))
        }
        // Other ways of writing this Mac, all refused before WebKit loads anything.
        for form in ["localhost", "trap.localhost", "[::1]", "2130706433", "127.1", "0.0.0.0"] {
            await #expect(throws: WebError.self, "\(form)") {
                try await session.fetch(try WebURL("http://\(form):\(port)/"))
            }
        }
        #expect(trap.count == 0)

        // A name goes to the proxy, which resolves it itself (here: no DNS), refuses, and records it.
        await #expect(throws: WebError.refused("no_address")) {
            try await session.fetch(try WebURL("https://example.com/"))
        }
        try await Task.sleep(for: .milliseconds(200))
        let rows = try await stores.audit.entries(
            matching: AuditFilter(taskID: task, action: .webRequest),
            before: nil,
            limit: 50
        )
        #expect(
            rows.contains { $0.outcome == .denied && $0.detail.values["decision"] == .string("no_address") }
        )
        #expect(rows.contains { $0.detail.values["host"] == .string("example.com") })

        // After close the credential is gone: the proxy turns the next load away.
        await session.close()
        #expect(fetcher.proxy.credentials.taskID(for: nil) == nil)
    }

    /// WebKit does not send loopback through a proxy, so a page's own requests to this Mac must
    /// be blocked inside WebKit: subresources, fetch, frames, forms and redirects alike.
    @Test func aPageCannotReachThisMacEither() async throws {
        let trap = try Trap()
        let port = try await trap.start()
        defer { trap.listener.cancel() }
        let html = """
            <html><head><link rel="stylesheet" href="http://[::1]:\(port)/s.css">
            <script src="http://127.0.0.1:\(port)/a.js"></script></head><body><main>
            <p>Hello</p><iframe src="http://localhost:\(port)/f"></iframe>
            <img src="http://127.0.0.1:\(port)/i.png">
            <script>fetch("http://127.0.0.1:\(port)/x"); fetch("http://x.localhost:\(port)/y");
            new Image().src = "http://0.0.0.0:\(port)/z";
            try { new WebSocket("ws://127.0.0.1:\(port)/w"); } catch (e) {}</script>
            </main></body></html>
            """
        // An http base, so mixed-content blocking plays no part.
        let page = try await PageLoader.read(html: html, baseURL: URL(string: "http://example.com/")!)
        #expect(page.markdown.contains("Hello"))
        try await Task.sleep(for: .milliseconds(500))
        #expect(trap.count == 0)
    }

    @Test func stopAllStopsTheProxy() async throws {
        let stores = try MinionsStores.inMemory()
        let fetcher = WebKitFetcher(resolver: NoDNS())
        _ = try await fetcher.openSession(taskID: UUID(), audit: stores.audit)
        #expect(fetcher.proxy.port != nil)
        await fetcher.stopAll()
        #expect(fetcher.proxy.port == nil)
    }
}

/// Reaches the internet (Google Public DNS, example.com, DuckDuckGo). MINIONS_LIVE_WEB=1.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["MINIONS_LIVE_WEB"] == "1"))
struct LiveWebKitTests {
    @Test func fetchesAPageThroughTheProxy() async throws {
        let stores = try MinionsStores.inMemory()
        let fetcher = WebKitFetcher()
        defer { fetcher.proxy.stop() }
        let task = UUID()
        let session = try await fetcher.openSession(taskID: task, audit: stores.audit)
        let page = try await session.fetch(try WebURL("https://example.com/"))
        #expect(page.title == "Example Domain")
        #expect(page.markdown.contains("Example Domain"))
        #expect(page.status == 200)
        // Closing drops the task's kept-alive tunnel, so its record is written now, not minutes later.
        await session.close()
        try await Task.sleep(for: .milliseconds(300))
        let rows = try await stores.audit.entries(
            matching: AuditFilter(taskID: task, action: .webRequest),
            before: nil,
            limit: 50
        )
        #expect(rows.contains { $0.detail.values["host"] == .string("example.com") })
    }

    @Test func searchesDuckDuckGo() async throws {
        let stores = try MinionsStores.inMemory()
        let fetcher = WebKitFetcher()
        defer { fetcher.proxy.stop() }
        let session = try await fetcher.openSession(taskID: UUID(), audit: stores.audit)
        let results = try await session.search(try WebQuery("rust programming language official site"))
        #expect(!results.isEmpty)
        #expect(
            results.contains { $0.url.host()?.hasSuffix("rust-lang.org") == true },
            "\(results.map(\.url))"
        )
        await session.close()
    }
}
