import Foundation
import MinionsCore
import Synchronization

/// A scripted web for tests and the stub backend: canned search results and pages, no network.
/// Records what was asked and how many sessions were opened and closed.
public final class StubWeb: WebFetching, Sendable {
    private struct State {
        var opened = 0
        var closed = 0
        var queries: [WebQuery] = []
        var fetched: [URL] = []
        var screenshotted: [URL] = []
        var auditGiven = 0
        var stopped = 0
    }

    private let results: [WebResult]
    private let pages: [String: WebPage]
    private let screenshots: [String: WebScreenshot]
    private let failure: WebError?
    private let state = Mutex(State())

    /// `pages` and `screenshots` are keyed by the validated address's text (fragment already
    /// dropped). A page not in them answers HTTP 404. With `failure`, every call throws it.
    public init(
        results: [WebResult] = [],
        pages: [String: WebPage] = [:],
        screenshots: [String: WebScreenshot] = [:],
        failure: WebError? = nil
    ) {
        self.results = results
        self.pages = pages
        self.screenshots = screenshots
        self.failure = failure
    }

    public var opened: Int { state.withLock { $0.opened } }
    public var closed: Int { state.withLock { $0.closed } }
    public var queries: [WebQuery] { state.withLock { $0.queries } }
    public var fetched: [URL] { state.withLock { $0.fetched } }
    public var screenshotted: [URL] { state.withLock { $0.screenshotted } }
    public var auditGiven: Int { state.withLock { $0.auditGiven } }
    public var stopped: Int { state.withLock { $0.stopped } }

    public func openSession(taskID: UUID, audit: any AuditLog) async throws -> any WebSession {
        state.withLock {
            $0.opened += 1
            $0.auditGiven += 1
        }
        return Session(web: self)
    }

    public func stopAll() async {
        state.withLock { $0.stopped += 1 }
    }

    private final class Session: WebSession {
        let web: StubWeb
        private let isClosed = Mutex(false)

        init(web: StubWeb) { self.web = web }

        var searchProvider: String { "stub" }

        func search(_ query: WebQuery) async throws -> [WebResult] {
            web.state.withLock { $0.queries.append(query) }
            if let failure = web.failure { throw failure }
            return Array(web.results.prefix(query.limit))
        }

        func fetch(_ url: WebURL) async throws -> WebPage {
            web.state.withLock { $0.fetched.append(url.url) }
            if let failure = web.failure { throw failure }
            guard let page = web.pages[url.url.absoluteString] else { throw WebError.http(404) }
            return page
        }

        func screenshot(_ url: WebURL) async throws -> WebScreenshot {
            web.state.withLock { $0.screenshotted.append(url.url) }
            if let failure = web.failure { throw failure }
            guard let shot = web.screenshots[url.url.absoluteString] else { throw WebError.http(404) }
            return shot
        }

        func close() async {
            let first = isClosed.withLock { closed in
                defer { closed = true }
                return !closed
            }
            if first { web.state.withLock { $0.closed += 1 } }
        }
    }
}
