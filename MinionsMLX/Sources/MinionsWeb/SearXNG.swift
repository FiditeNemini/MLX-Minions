import Foundation
import MinionsCore
import MinionsEngine

// D-031 (user, 19 Nov): the user's self-hosted SearXNG on this Mac answers `web_search`. It
// listens on loopback or the LAN, which the egress proxy and D-030 refuse by design, so it is a
// host-side provider: the app calls only the one origin the user configured, directly, with its
// JSON API (`/search?q=…&format=json`, which the instance must allow in `search.formats`). The
// model never supplies or sees that address; its results are validated like any other and a
// `web_fetch` of one still goes through the proxy. Redirects are not followed. SearXNG's own
// outbound traffic is the instance's, outside our proxy and audit.

/// Where a managed SearXNG is reached (D-033): the app runs it and hands out its loopback origin
/// on demand. Implemented over `SearXNGService` in `MinionsMLX`.
public protocol SearXNGOriginSource: Sendable {
    /// The origin of a running instance, started if needed.
    func origin() async throws -> URL
    /// Stops it (web access switched off, or the process is ending).
    func stop() async
}

/// Which search provider answers `web_search` (one setting; no silent fallback).
public enum SearchChoice: Sendable, Equatable {
    case duckDuckGo
    /// The user's own instance at this origin (D-031).
    case searxng(URL)
    /// The app's own instance (D-033).
    case managedSearXNG(any SearXNGOriginSource)

    var name: String {
        switch self {
        case .duckDuckGo: "duckduckgo"
        case .searxng, .managedSearXNG: "searxng"
        }
    }

    /// The word for `--searxng` that picks the app's own instance.
    public static let managedKeyword = "managed"

    public static func == (a: SearchChoice, b: SearchChoice) -> Bool {
        switch (a, b) {
        case (.duckDuckGo, .duckDuckGo): true
        case (.searxng(let x), .searxng(let y)): x == y
        case (.managedSearXNG, .managedSearXNG): true
        default: false
        }
    }
}

public enum SearXNG {
    static let maxBytes = 2 * 1024 * 1024
    public static let usage = "the SearXNG address must be a plain http(s) base such as http://127.0.0.1:8888"

    /// The configured base: http(s), a host, an optional base path; no user, password, query or
    /// fragment. A trailing slash is dropped.
    public static func origin(_ text: String) throws(WebError) -> URL {
        guard var parts = URLComponents(string: text.trimmingCharacters(in: .whitespaces)),
            let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
            let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
            parts.query == nil, parts.fragment == nil
        else { throw .unavailable(usage) }
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        guard let url = parts.url else { throw .unavailable(usage) }
        return url
    }

    static func searchURL(origin: URL, query: WebQuery) -> URL {
        let q =
            query.text.addingPercentEncoding(
                withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-._~"))
            ) ?? ""
        return URL(string: origin.absoluteString + "/search?q=" + q + "&format=json")!
    }

    private struct Page: Decodable {
        struct Item: Decodable {
            var url: String?
            var title: String?
            var content: String?
        }
        var results: [Item]
    }

    static func results(from data: Data, limit: Int) throws(WebError) -> [WebResult] {
        guard let page = try? JSONDecoder().decode(Page.self, from: data) else { throw .loadFailed }
        var seen = Set<String>()
        var out: [WebResult] = []
        for item in page.results {
            guard let raw = item.url, let url = try? WebURL(raw).url, seen.insert(url.absoluteString).inserted
            else {
                continue
            }
            out.append(WebResult(title: item.title ?? "", url: url, snippet: item.content ?? ""))
            if out.count == limit { break }
        }
        return out
    }

    /// Refuses every redirect: the configured origin answers, or nothing does.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? { nil }
    }

    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }()

    static func search(_ choice: SearchChoice, query: WebQuery) async throws -> [WebResult]? {
        switch choice {
        case .duckDuckGo: return nil
        case .searxng(let origin): return try await search(origin: origin, query: query)
        case .managedSearXNG(let source):
            return try await search(origin: try await source.origin(), query: query)
        }
    }

    public static func search(origin: URL, query: WebQuery) async throws -> [WebResult] {
        var request = URLRequest(url: searchURL(origin: origin, query: query))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: NoRedirects())
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .timedOut {
            throw WebError.timedOut
        } catch {
            throw WebError.unavailable("the configured SearXNG search did not answer (is it running?)")
        }
        guard let http = response as? HTTPURLResponse else { throw WebError.loadFailed }
        guard http.statusCode == 200 else { throw WebError.http(http.statusCode) }
        guard data.count <= maxBytes else { throw WebError.tooLarge }
        return try results(from: data, limit: query.limit)
    }
}
