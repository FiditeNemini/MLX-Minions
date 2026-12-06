import Foundation
import MinionsCore
import MinionsTelemetry
import os

// ST-004: the web contract between the agent's web tools and whatever reaches the internet (the
// Swift egress proxy and WebKit in MinionsMLX; `StubWeb` here). Web access has three locks, each
// enough on its own (docs/dev/phase5-web.md): the app-wide switch (`WebSessions.isEnabled`,
// default off), the task's `webSearch` / `webFetch` grants (the registry), and the per-task
// session the controller opens and closes (its proxy credential lives and dies with it). The
// model never sees a proxy, a credential or a host detail.

// MARK: - Validated input

/// Why the model's web input was refused before any traffic. The text is for the model.
public enum WebInputError: Error, Equatable, Sendable {
    case emptyQuery
    case queryTooLong(limit: Int)
    case invalidCharacter
    case notAURL
    case unsupportedScheme
    case credentialsInURL
    case urlTooLong(limit: Int)

    public var messageForModel: String {
        switch self {
        case .emptyQuery: "The search query is empty."
        case .queryTooLong(let limit): "The search query is longer than \(limit) bytes."
        case .invalidCharacter: "The input contains an invalid character."
        case .notAURL: "That is not a full web address. Give one like https://example.com/page."
        case .unsupportedScheme: "Only http and https addresses can be fetched."
        case .credentialsInURL: "Addresses with a user name or password are not allowed."
        case .urlTooLong(let limit): "The address is longer than \(limit) bytes."
        }
    }
}

/// A search query the model asked for: trimmed, 1–400 bytes, no control characters; the number of
/// results is clamped to 1–8 (Minions' bounds).
public struct WebQuery: Sendable, Hashable {
    public static let maxBytes = 400
    public static let maxLimit = 8
    public static let defaultLimit = 5

    public let text: String
    public let limit: Int

    public init(_ raw: String, limit: Int? = nil) throws(WebInputError) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw .emptyQuery }
        guard text.utf8.count <= Self.maxBytes else { throw .queryTooLong(limit: Self.maxBytes) }
        guard !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw .invalidCharacter
        }
        self.text = text
        self.limit = min(max(limit ?? Self.defaultLimit, 1), Self.maxLimit)
    }
}

/// An address the model asked for: http or https, a host, no user or password, at most 2048
/// bytes, no spaces or control characters; the fragment is dropped (it never leaves a browser).
/// This is shape only: whether the host is public is decided by the egress proxy, after it
/// resolves the name itself.
public struct WebURL: Sendable, Hashable {
    public static let maxBytes = 2048

    public let url: URL

    public init(_ raw: String) throws(WebInputError) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= Self.maxBytes else { throw .urlTooLong(limit: Self.maxBytes) }
        guard
            !trimmed.unicodeScalars.contains(where: {
                $0.properties.generalCategory == .control || $0.properties.isWhitespace
            })
        else { throw .invalidCharacter }
        guard var parts = URLComponents(string: trimmed), let scheme = parts.scheme?.lowercased() else {
            throw .notAURL
        }
        guard scheme == "http" || scheme == "https" else { throw .unsupportedScheme }
        guard let host = parts.host, !host.isEmpty else { throw .notAURL }
        guard parts.user == nil, parts.password == nil else { throw .credentialsInURL }
        parts.scheme = scheme
        parts.fragment = nil
        guard let url = parts.url else { throw .notAURL }
        self.url = url
    }
}

// MARK: - Results

public struct WebResult: Sendable, Equatable {
    public var title: String
    public var url: URL
    public var snippet: String

    public init(title: String, url: URL, snippet: String) {
        self.title = title
        self.url = url
        self.snippet = snippet
    }
}

/// A fetched page as readable markdown. `url` is where the page ended up, after redirects.
/// A rendered page (rt-006): where it ended up, its title, and the first screen as PNG bytes.
public struct WebScreenshot: Sendable, Equatable {
    public var url: URL
    public var title: String
    public var png: Data
    public var status: Int?

    public init(url: URL, title: String, png: Data, status: Int? = nil) {
        self.url = url
        self.title = title
        self.png = png
        self.status = status
    }
}

public struct WebPage: Sendable, Equatable {
    public var url: URL
    public var title: String
    public var markdown: String
    public var status: Int?

    public init(url: URL, title: String, markdown: String, status: Int? = nil) {
        self.url = url
        self.title = title
        self.markdown = markdown
        self.status = status
    }
}

/// Why a web request failed, as a fixed vocabulary: the agent hears what it can act on, the
/// audit trail gets a label, and no host detail travels with either.
public enum WebError: Error, Equatable, Sendable {
    /// The app-wide web switch is off.
    case disabled
    /// The egress policy refused the destination; the label is fixed (`private_address`, `port`,
    /// `no_address`, …), never the address.
    case refused(String)
    case timedOut
    /// The site answered with this HTTP status and no usable page.
    case http(Int)
    /// The site turned automated access away (a bot wall, a challenge page).
    case blocked
    case notText
    case tooLarge
    /// The page did not load (the connection failed, the page crashed the renderer, …).
    case loadFailed
    /// The web backend cannot run here (not built, no proxy). Said once; retrying will not help.
    case unavailable(String)

    public var messageForModel: String {
        switch self {
        case .disabled:
            "Web access is switched off in this app. Nothing was fetched; do not retry."
        case .refused(let label):
            // D-056: onion refusals say what the agent can do about them.
            OnionRefusal(rawValue: label)?.messageForModel
                ?? "The address was refused: it is not a public web address on port 80 or 443. Nothing was fetched."
        case .timedOut: "The site took too long to answer. Try another source."
        case .http(let status): "The site answered HTTP \(status)."
        case .blocked: "The site blocked automated access. Try another source."
        case .notText: "The page is not text that can be read."
        case .tooLarge: "The page is too large to read."
        case .loadFailed: "The page could not be loaded. Try another source."
        case .unavailable(let why): "Web access is not available: \(why). Do not retry."
        }
    }

    /// A fixed label for the audit trail.
    public var auditLabel: String {
        switch self {
        case .disabled: "web_off"
        case .refused(let label): label
        case .timedOut: "timeout"
        case .http: "http_status"
        case .blocked: "blocked"
        case .notText: "not_text"
        case .tooLarge: "too_large"
        case .loadFailed: "load_failed"
        case .unavailable: "unavailable"
        }
    }

    /// A refusal by policy (audited as `denied`) rather than a failure along the way (`error`).
    var isPolicy: Bool {
        switch self {
        case .disabled, .refused: true
        default: false
        }
    }
}

// MARK: - Backend seam

/// One task's way onto the web: its own non-persistent browser state and proxy credential. Opened
/// by the controller on the task's first web call, closed when the task rests.
public protocol WebSession: Sendable {
    /// Who answers `search` (D-031: "duckduckgo", "searxng", …), for the audit trail.
    var searchProvider: String { get }
    func search(_ query: WebQuery) async throws -> [WebResult]
    func fetch(_ url: WebURL) async throws -> WebPage
    /// rt-006 (D-076): renders the page and returns the first screen as PNG bytes (untrusted:
    /// the caller passes them through `ImageIntake`). Never called for onion sites.
    func screenshot(_ url: WebURL) async throws -> WebScreenshot
    /// Revokes the credential and drops the browser state. Idempotent.
    func close() async
}

/// What a backend provides: sessions on the web through its filtering egress proxy (WebKit in
/// MinionsMLX). Throws `WebError` when it cannot. `audit` is where the backend records each
/// request its proxy handles for the task.
public protocol WebFetching: Sendable {
    func openSession(taskID: UUID, audit: any AuditLog) async throws -> any WebSession
    /// The web switch went off: stop outright (the proxy stops listening, connections drop).
    func stopAll() async
}

extension WebFetching {
    public func stopAll() async {}
}

// MARK: - Sessions per task

/// Which task has which web session in this process, and the app-wide web switch. Off (the
/// default) means no session can be opened and switching off closes every open one at once.
public actor WebSessions {
    private static let log = Logger(subsystem: "com.willdee.minions", category: "web")

    private let fetcher: any WebFetching
    private let audit: any AuditLog
    private var sessions: [UUID: any WebSession] = [:]
    public private(set) var isEnabled = false

    public init(fetcher: any WebFetching, audit: any AuditLog) {
        self.fetcher = fetcher
        self.audit = audit
    }

    public func setEnabled(_ on: Bool) async {
        guard on != isEnabled else { return }
        isEnabled = on
        EngineTelemetry.record(.web, "switch", fields: ["on": .bool(on)])
        Self.log.info("web access switched \(on ? "on" : "off", privacy: .public)")
        if !on {
            await closeAll()
            await fetcher.stopAll()
        }
    }

    /// The task's session, opened on first use. Throws `WebError.disabled` while the switch is off.
    public func session(for taskID: UUID) async throws -> any WebSession {
        guard isEnabled else { throw WebError.disabled }
        if let open = sessions[taskID] { return open }
        let opened = try await fetcher.openSession(taskID: taskID, audit: audit)
        // The switch may have gone off, or another call opened one, while this one was opening.
        guard isEnabled else {
            await opened.close()
            throw WebError.disabled
        }
        if let raced = sessions[taskID] {
            await opened.close()
            return raced
        }
        // tel-instrument: a telemetry build records each search, fetch and screenshot.
        let session: any WebSession =
            DebugTelemetry.isCompiledIn ? TelemetryWebSession(base: opened, taskID: taskID) : opened
        sessions[taskID] = session
        Self.log.info("web session opened for task \(taskID.uuidString, privacy: .public)")
        EngineTelemetry.record(
            .web,
            "session_opened",
            task: taskID,
            fields: ["provider": .string(opened.searchProvider)]
        )
        return session
    }

    public func close(taskID: UUID) async {
        guard let session = sessions.removeValue(forKey: taskID) else { return }
        await session.close()
        Self.log.info("web session closed for task \(taskID.uuidString, privacy: .public)")
        EngineTelemetry.record(.web, "session_closed", task: taskID)
    }

    public func closeAll() async {
        for id in Array(sessions.keys) { await close(taskID: id) }
    }

    public var openTaskIDs: Set<UUID> { Set(sessions.keys) }
}
