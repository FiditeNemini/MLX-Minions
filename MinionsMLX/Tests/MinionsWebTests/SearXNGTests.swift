import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Network
import Synchronization
import Testing

@testable import MinionsWeb

// D-031: the user's own SearXNG on this Mac answers `web_search`. The app calls only the one
// configured origin (its JSON API), directly, never a URL from the model.

private struct NoDNS: EgressResolving {
    func resolve(_ name: String) async throws -> [EgressAddress] { throw DNSError.serverFailure }
}

/// A one-reply HTTP server on 127.0.0.1 standing in for SearXNG; records the request heads.
private final class FakeSearXNG: Sendable {
    let listener: NWListener
    let reply: String
    private let seen = Mutex<[String]>([])
    var requests: [String] { seen.withLock { $0 } }

    init(reply: String) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        self.reply = reply
    }

    static func json(_ body: String, status: String = "200 OK", extra: String = "") -> String {
        "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\n\(extra)Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
    }

    func start() async throws -> UInt16 {
        let queue = DispatchQueue(label: "fake-searxng")
        listener.newConnectionHandler = { [self] connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { data, _, _, _ in
                self.seen.withLock { $0.append(String(decoding: data ?? Data(), as: UTF8.self)) }
                connection.send(
                    content: Data(self.reply.utf8),
                    completion: .contentProcessed { _ in connection.cancel() }
                )
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            let once = Once(continuation)
            listener.stateUpdateHandler = { [listener] state in
                if case .ready = state { once.resume(.success(listener.port!.rawValue)) }
                if case .failed(let error) = state { once.resume(.failure(error)) }
            }
            listener.start(queue: queue)
        }
    }
}

private final class FakeSource: SearXNGOriginSource {
    let url: URL
    let asked = Mutex(0)
    let stopped = Mutex(0)
    init(_ url: URL) { self.url = url }
    func origin() async throws -> URL {
        asked.withLock { $0 += 1 }
        return url
    }
    func stop() async { stopped.withLock { $0 += 1 } }
}

private let fixture = #"""
    {"query":"rust","number_of_results":0,"results":[
      {"url":"https://www.rust-lang.org/","title":"Rust Programming Language","content":"A language empowering everyone","engine":"google"},
      {"url":"javascript:alert(1)","title":"bad","content":"x","engine":"x"},
      {"url":"https://www.rust-lang.org/","title":"dup","content":"dup","engine":"bing"},
      {"url":"https://en.wikipedia.org/wiki/Rust_(programming_language)","title":"Rust - Wikipedia","content":"Rust is a general-purpose language","engine":"wikipedia"},
      {"title":"no url","content":"x"},
      {"url":"https://doc.rust-lang.org/book/","title":"The Book","content":"Learn Rust"}
    ]}
    """#

@Suite(.serialized) struct SearXNGTests {
    @Test func resultsAreValidatedDedupedAndLimited() throws {
        let results = try SearXNG.results(from: Data(fixture.utf8), limit: 2)
        #expect(
            results.map(\.url.absoluteString) == [
                "https://www.rust-lang.org/", "https://en.wikipedia.org/wiki/Rust_(programming_language)",
            ]
        )
        #expect(results[0].snippet == "A language empowering everyone")
        #expect(try SearXNG.results(from: Data(fixture.utf8), limit: 8).count == 3)
        #expect(throws: WebError.self) { try SearXNG.results(from: Data("<html>".utf8), limit: 5) }
    }

    @Test func theOriginIsOneHTTPBaseWithoutCredentialsOrQuery() throws {
        #expect(try SearXNG.origin("http://127.0.0.1:8888").absoluteString == "http://127.0.0.1:8888")
        #expect(
            try SearXNG.origin("http://localhost:8888/searxng/").absoluteString
                == "http://localhost:8888/searxng"
        )
        for bad in [
            "ftp://127.0.0.1", "http://u:p@127.0.0.1:8888", "http://127.0.0.1:8888/?q=x", "127.0.0.1:8888",
            "http://",
        ] {
            #expect(throws: WebError.self, "\(bad)") { try SearXNG.origin(bad) }
        }
        let url = SearXNG.searchURL(
            origin: try SearXNG.origin("http://127.0.0.1:8888/searxng"),
            query: try WebQuery("rust & cargo")
        )
        #expect(url.absoluteString == "http://127.0.0.1:8888/searxng/search?q=rust%20%26%20cargo&format=json")
    }

    @Test func aSessionSearchesTheConfiguredInstanceDirectly() async throws {
        let server = try FakeSearXNG(reply: FakeSearXNG.json(fixture))
        let port = try await server.start()
        defer { server.listener.cancel() }
        let fetcher = WebKitFetcher(
            resolver: NoDNS(),
            search: .searxng(try SearXNG.origin("http://127.0.0.1:\(port)"))
        )
        defer { fetcher.proxy.stop() }
        let session = try await fetcher.openSession(taskID: UUID(), audit: try MinionsStores.inMemory().audit)
        #expect(session.searchProvider == "searxng")
        let results = try await session.search(try WebQuery("rust lang", limit: 5))
        #expect(results.count == 3)
        let head = try #require(server.requests.first)
        #expect(head.hasPrefix("GET /search?q=rust%20lang&format=json HTTP/1.1"))
        // Nothing of the task's goes to the instance: no proxy credential, no cookies.
        #expect(!head.lowercased().contains("proxy-authorization") && !head.lowercased().contains("cookie"))
    }

    @Test func aRedirectIsNotFollowed() async throws {
        let server = try FakeSearXNG(
            reply: FakeSearXNG.json("", status: "302 Found", extra: "Location: http://10.0.0.1/\r\n")
        )
        let port = try await server.start()
        defer { server.listener.cancel() }
        let fetcher = WebKitFetcher(
            resolver: NoDNS(),
            search: .searxng(try SearXNG.origin("http://127.0.0.1:\(port)"))
        )
        defer { fetcher.proxy.stop() }
        let session = try await fetcher.openSession(taskID: UUID(), audit: try MinionsStores.inMemory().audit)
        await #expect(throws: WebError.http(302)) { try await session.search(try WebQuery("x")) }
        #expect(server.requests.count == 1)
    }

    @Test func anInstanceThatIsNotRunningSaysSo() async throws {
        // Port 9 (discard) on loopback: nothing listens.
        let fetcher = WebKitFetcher(
            resolver: NoDNS(),
            search: .searxng(try SearXNG.origin("http://127.0.0.1:9"))
        )
        defer { fetcher.proxy.stop() }
        let session = try await fetcher.openSession(taskID: UUID(), audit: try MinionsStores.inMemory().audit)
        do {
            _ = try await session.search(try WebQuery("x"))
            Issue.record("expected a failure")
        } catch let error as WebError {
            guard case .unavailable(let why) = error else {
                Issue.record("\(error)")
                return
            }
            #expect(why.contains("SearXNG"))
        }
    }

    @Test func theManagedInstanceIsAskedForItsOriginOnSearchAndStoppedWithTheWeb() async throws {
        let server = try FakeSearXNG(reply: FakeSearXNG.json(fixture))
        let port = try await server.start()
        defer { server.listener.cancel() }
        let source = FakeSource(URL(string: "http://127.0.0.1:\(port)")!)
        let fetcher = WebKitFetcher(resolver: NoDNS(), search: .managedSearXNG(source))
        defer { fetcher.proxy.stop() }
        let session = try await fetcher.openSession(taskID: UUID(), audit: try MinionsStores.inMemory().audit)
        #expect(source.asked.withLock { $0 } == 0)  // not started by opening a session
        #expect(session.searchProvider == "searxng")
        #expect(try await session.search(try WebQuery("rust", limit: 5)).count == 3)
        #expect(source.asked.withLock { $0 } == 1)
        await fetcher.stopAll()
        #expect(source.stopped.withLock { $0 } == 1)
    }

    @Test func theSearchChoiceCanChangeAndAManagedOneIsStoppedWhenLeft() async throws {
        let server = try FakeSearXNG(reply: FakeSearXNG.json(fixture))
        let port = try await server.start()
        defer { server.listener.cancel() }
        let source = FakeSource(URL(string: "http://127.0.0.1:9")!)
        let fetcher = WebKitFetcher(resolver: NoDNS(), search: .managedSearXNG(source))
        defer { fetcher.proxy.stop() }
        await fetcher.setSearch(.searxng(try SearXNG.origin("http://127.0.0.1:\(port)")))
        #expect(source.stopped.withLock { $0 } == 1)
        let session = try await fetcher.openSession(taskID: UUID(), audit: try MinionsStores.inMemory().audit)
        #expect(try await session.search(try WebQuery("rust", limit: 5)).count == 3)
        #expect(source.asked.withLock { $0 } == 0)
        await fetcher.setSearch(.duckDuckGo)
        #expect(fetcher.search == .duckDuckGo)
        #expect(session.searchProvider == "duckduckgo")
    }
}
