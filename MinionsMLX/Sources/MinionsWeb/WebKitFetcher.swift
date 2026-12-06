import Foundation
import MinionsCore
import MinionsEngine
import Synchronization
import os

// ST-004: the production `WebFetching`. One egress proxy per fetcher (one per process), started on
// the first session and stopped when web access is switched off. Each task's session gets its own
// proxy credential, revoked on close; each page is loaded in a fresh non-persistent WebKit store
// whose only route out is that proxy. The proxy's records go to the task's audit log, and a
// refusal it gave during a load is what the agent hears (not WebKit's generic error).

public final class WebKitFetcher: WebFetching, Sendable {
    private static let log = Logger(subsystem: "com.willdee.minions", category: "web")

    let proxy: EgressProxy
    struct State {
        var audits: [UUID: any AuditLog] = [:]
        /// The last refusal the proxy gave each task, cleared before each load.
        var refusals: [UUID: String] = [:]
    }

    final class Shared: Sendable {
        let lock = Mutex(State())
    }

    private let shared: Shared
    private let searchChoice: Mutex<SearchChoice>
    /// Which provider answers `web_search` (D-031, D-033). Changed in Settings (`setSearch`).
    public var search: SearchChoice { searchChoice.withLock { $0 } }

    /// p8-exits (ST-005): the proxy's exit; open connections are dropped when it changes.
    public func setExit(_ exit: EgressExit) { proxy.setExit(exit) }
    public var exit: EgressExit { proxy.exit }
    /// D-056: the managed exit's Tor SOCKS address, when it runs Tor; nil means onion sites are
    /// refused (`onion_unavailable`). Never a clearnet path: only `OnionFetcher` uses it.
    private let onionExit = Mutex<SocksEndpoint?>(nil)
    public func setOnionExit(_ tor: SocksEndpoint?) { onionExit.withLock { $0 = tor } }
    /// One guarded onion page through `tor` (for `check-exit`; tasks go through a session).
    public static func fetchOnion(_ url: URL, via tor: SocksEndpoint) async throws -> WebPage {
        try await OnionFetcher.fetch(url, via: tor)
    }
    public var onionSocks: SocksEndpoint? { onionExit.withLock { $0 } }

    /// Proves a VPN exit carries traffic (a lookup through it); nothing to do when direct.
    public func checkExit() async throws { try await proxy.checkExit() }

    public init(resolver: any EgressResolving = DoHResolver(), search: SearchChoice = .duckDuckGo) {
        self.searchChoice = Mutex(search)
        let shared = Shared()
        self.shared = shared
        proxy = EgressProxy(resolver: resolver) { record in
            guard let taskID = record.taskID else { return }
            let audit = shared.lock.withLock { state -> (any AuditLog)? in
                if record.decision != "allowed" && record.decision != "timeout"
                    && record.decision != "connect_failed"
                {
                    state.refusals[taskID] = record.decision
                }
                return state.audits[taskID]
            }
            if let audit, let draft = record.auditDraft {
                Task { try? await audit.append(draft) }
            }
        }
    }

    public func openSession(taskID: UUID, audit: any AuditLog) async throws -> any WebSession {
        let port: UInt16
        do { port = try await proxy.start() } catch {
            throw WebError.unavailable("the egress proxy could not start")
        }
        shared.lock.withLock { $0.audits[taskID] = audit }
        let secret = proxy.credentials.issue(for: taskID)
        return Session(fetcher: self, taskID: taskID, port: port, secret: secret)
    }

    /// Picks another search provider; the next search uses it. A managed SearXNG that is no
    /// longer chosen is stopped (no silent fallback: a search never switches by itself).
    public func setSearch(_ choice: SearchChoice) async {
        let old = searchChoice.withLock { current -> SearchChoice in
            let previous = current
            current = choice
            return previous
        }
        if case .managedSearXNG(let source) = old, old != choice { await source.stop() }
    }

    public func stopAll() async {
        if case .managedSearXNG(let source) = search { await source.stop() }
        proxy.stop()
        shared.lock.withLock { $0 = State() }
    }

    /// Hosts a URL parser may read as an IPv4 address (`2130706433`, `127.1`, `0x7f.1`).
    static func looksNumeric(_ host: String) -> Bool {
        guard let last = host.split(separator: ".").last else { return false }
        return last.allSatisfy(\.isNumber) || last.lowercased().hasPrefix("0x")
    }

    fileprivate func clearRefusal(_ taskID: UUID) {
        _ = shared.lock.withLock { $0.refusals.removeValue(forKey: taskID) }
    }

    fileprivate func refusal(_ taskID: UUID) -> String? {
        shared.lock.withLock { $0.refusals[taskID] }
    }

    fileprivate func revoke(_ taskID: UUID) {
        proxy.drop(task: taskID)
    }

    /// Loads through the task's credential and maps failures to what the agent can act on.
    fileprivate func load(_ url: URL, _ session: Session, script: String, capture: Bool = false) async throws
        -> LoadedPage
    {
        // WebKit does not proxy loopback, so the address is checked here first: a literal for
        // this Mac or a private network, a local name, or a port other than 80/443 never reaches
        // WebKit. Names are left to the proxy, which resolves them itself.
        let policy = EgressPolicy(localAddresses: EgressAddress.interfaceAddresses())
        let port = url.port ?? (url.scheme == "https" ? 443 : 80)
        if let host = url.host(percentEncoded: false) {
            let literal = url.host?.hasPrefix("[") == true || host.contains(":") ? "[\(host)]" : host
            if case .refused(let refusal) = policy.checkDestination(host: literal, port: port) {
                throw WebError.refused(refusal.rawValue)
            }
            if EgressAddress(literal) == nil && Self.looksNumeric(host) {
                throw WebError.refused(EgressRefusal.notPublicName.rawValue)
            }
        }
        clearRefusal(session.taskID)
        do {
            return try await PageLoader.load(
                url,
                proxyPort: session.port,
                secret: session.secret,
                script: script,
                capture: capture
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The proxy writes its record before it answers, so a refusal is already here.
            if let label = refusal(session.taskID) { throw WebError.refused(label) }
            switch error as? LoadFailure {
            case .timedOut: throw WebError.timedOut
            case .notText: throw WebError.notText
            case .tooLarge: throw WebError.tooLarge
            default: throw WebError.loadFailed
            }
        }
    }

    final class Session: WebSession {
        let fetcher: WebKitFetcher
        let taskID: UUID
        let port: UInt16
        let secret: String

        init(fetcher: WebKitFetcher, taskID: UUID, port: UInt16, secret: String) {
            self.fetcher = fetcher
            self.taskID = taskID
            self.port = port
            self.secret = secret
        }

        func fetch(_ url: WebURL) async throws -> WebPage {
            // D-056: onion names never reach WebKit, the proxy or any resolver. (The task's Onion
            // grant was checked by the controller before this call.)
            if OnionAddress.isOnionHost(url.url.host() ?? "") {
                guard let tor = fetcher.onionSocks else {
                    throw WebError.refused(OnionRefusal.unavailable.rawValue)
                }
                return try await OnionFetcher.fetch(url.url, via: tor)
            }
            let loaded = try await fetcher.load(url.url, self, script: PageScripts.reader)
            let (title, markdown) = try Reader.decode(loaded.json)
            if let status = loaded.status, status >= 400,
                markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                throw WebError.http(status)
            }
            // Some pages carry their name only in <title> (example.com: a paragraph and a script).
            let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let body =
                trimmedTitle.isEmpty || markdown.contains(trimmedTitle)
                ? markdown : "# \(trimmedTitle)\n\n" + markdown
            return WebPage(url: loaded.finalURL, title: title, markdown: body, status: loaded.status)
        }

        /// rt-006: the page rendered with its pictures, through the same proxy and checks as
        /// `fetch`. The engine refuses onion sites before this; refused here too, never rendered.
        func screenshot(_ url: WebURL) async throws -> WebScreenshot {
            if OnionAddress.isOnionHost(url.url.host() ?? "") {
                throw WebError.refused(OnionRefusal.textOnly.rawValue)
            }
            let loaded = try await fetcher.load(url.url, self, script: PageScripts.reader, capture: true)
            guard let png = loaded.png else { throw WebError.loadFailed }
            if let status = loaded.status, status >= 400 { throw WebError.http(status) }
            let title = (try? Reader.decode(loaded.json))?.title ?? ""
            return WebScreenshot(url: loaded.finalURL, title: title, png: png, status: loaded.status)
        }

        var searchProvider: String { fetcher.search.name }

        func search(_ query: WebQuery) async throws -> [WebResult] {
            if let results = try await SearXNG.search(fetcher.search, query: query) { return results }
            let loaded = try await fetcher.load(
                DuckDuckGo.searchURL(for: query),
                self,
                script: PageScripts.duckDuckGo
            )
            return try DuckDuckGo.results(from: loaded.json, limit: query.limit)
        }

        func close() async {
            fetcher.revoke(taskID)
        }
    }
}

/// DuckDuckGo's HTML results page (D-029: no key). Fragile by nature: a changed page shows up as
/// no results, and a bot challenge as `blocked`.
enum DuckDuckGo {
    static func searchURL(for query: WebQuery) -> URL {
        var parts = URLComponents(string: "https://html.duckduckgo.com/html/")!
        parts.percentEncodedQueryItems = [
            URLQueryItem(
                name: "q",
                value: query.text.addingPercentEncoding(
                    withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-._~"))
                )
            )
        ]
        return parts.url!
    }

    /// The page a result link leads to: DuckDuckGo wraps it as `//duckduckgo.com/l/?uddg=<url>`.
    /// Its own pages (ads, `y.js`) and anything that is not a valid public http(s) URL are dropped.
    static func target(of href: String) -> URL? {
        guard !href.isEmpty,
            let link = URL(string: href, relativeTo: URL(string: "https://html.duckduckgo.com/"))
        else {
            return nil
        }
        var candidate = link.absoluteURL.absoluteString
        if let host = link.absoluteURL.host(), host == "duckduckgo.com" || host.hasSuffix(".duckduckgo.com") {
            guard link.absoluteURL.path() == "/l/",
                let wrapped = URLComponents(url: link.absoluteURL, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "uddg" })?.value
            else { return nil }
            candidate = wrapped
        }
        guard let url = try? WebURL(candidate).url, let host = url.host(), !host.hasSuffix("duckduckgo.com")
        else {
            return nil
        }
        return url
    }

    private struct Page: Decodable {
        struct Item: Decodable {
            var title: String
            var href: String
            var snippet: String
        }
        var results: [Item]
        var blocked: Bool
    }

    static func results(from json: String, limit: Int) throws -> [WebResult] {
        guard let page = try? JSONDecoder().decode(Page.self, from: Data(json.utf8)) else {
            throw WebError.loadFailed
        }
        if page.blocked { throw WebError.blocked }
        var seen = Set<String>()
        var out: [WebResult] = []
        for item in page.results {
            guard let url = target(of: item.href), seen.insert(url.absoluteString).inserted else { continue }
            out.append(WebResult(title: item.title, url: url, snippet: item.snippet))
            if out.count == limit { break }
        }
        return out
    }
}
