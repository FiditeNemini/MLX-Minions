import CryptoKit
import Foundation
import MinionsCore
import Synchronization

// p7-observer slice 1 (OB-002, ST-008, D-052): a read-only Kanban for viewers in a browser,
// served on 127.0.0.1 only. Viewers see the content-free status envelope (OB-001) and nothing
// else: no titles, requests, answers, agent names or files. They sign in with a viewer code the
// app shows; a new code signs every viewer out. The app's own authority stays in-process (there
// is no app route on the server), which is the ST-008 split in its simplest form. This file is
// the pure part: the board, viewer access and the HTTP surface.

// MARK: - Board

/// One task as a viewer sees it.
public struct ObserverCard: Codable, Hashable, Sendable {
    public var id: String
    public var parent: String?
    /// D-060: the agent as a letter ("A", "B", … by first appearance on this board), never its id
    /// or name, so a viewer sees which tasks share an agent and nothing else about it.
    public var agent: String
    /// D-061 (user): the agent's own name, when the user lets viewers see names (else absent).
    /// User text: cleaned by `ObserverBoard.cleanName`, drawn with `textContent` only.
    public var agentName: String?
    public var column: String
    public var event: String
    /// What a waiting task waits for: "user" or "modelSlot" (enumerated, never free text).
    public var waitingOn: String?
    /// When the board first saw the task (for time to finish).
    public var created: Date
    public var updated: Date
    public var toolCalls: Int
    public var tokens: Int
}

public struct ObserverSnapshot: Codable, Equatable, Sendable {
    public var columns: [String]
    public var counts: [String: Int]
    public var cards: [ObserverCard]
    /// The newest status sequence folded in.
    public var sequence: UInt64
}

/// Folds status events into columns that follow the task lifecycle (no invented stages).
public struct ObserverBoard: Sendable {
    public static let columns = ["queued", "running", "waiting", "completed", "failed", "cancelled"]
    /// Cards kept (the newest by update); older finished ones drop off.
    public static let maxCards = 500

    /// Distinct agents lettered (bounded: past it, agents share "?").
    public static let maxAgents = 1000

    /// Longest agent name a viewer sees.
    public static let maxNameLength = 60

    public private(set) var cards: [UUID: ObserverCard] = [:]
    public private(set) var sequence: UInt64 = 0
    private var letters: [UUID: String] = [:]
    private var ids: [String: UUID] = [:]
    /// D-061: agent names to show (empty: names off). Applied when cards are read, so a rename or
    /// switching names off reaches the next snapshot and every card after it.
    public var names: [UUID: String] = [:]

    public init() {}

    /// The card the event made or changed, or nil for an older event.
    @discardableResult
    public mutating func apply(_ event: StatusEvent) -> ObserverCard? {
        guard event.sequence > sequence || event.sequence == 0 else { return nil }
        sequence = max(sequence, event.sequence)
        // A running task queued behind the model still shows as running.
        let card = ObserverCard(
            id: event.taskID.uuidString.lowercased(),
            parent: event.parentID?.uuidString.lowercased(),
            agent: letter(for: event.agentID),
            agentName: nil,
            column: event.state.rawValue,
            event: event.event.rawValue,
            waitingOn: event.event == .answered || event.event == .resumed ? nil : event.reason?.rawValue,
            created: cards[event.taskID]?.created ?? event.timestamp,
            updated: event.timestamp,
            toolCalls: event.toolCalls,
            tokens: event.tokens
        )
        cards[event.taskID] = card
        if cards.count > Self.maxCards, let oldest = cards.min(by: { $0.value.updated < $1.value.updated }) {
            cards[oldest.key] = nil
        }
        return named(card)
    }

    private func named(_ card: ObserverCard) -> ObserverCard {
        var card = card
        card.agentName = ids[card.agent].flatMap { names[$0] }.flatMap(Self.cleanName)
        return card
    }

    /// One line, no control characters, at most `maxNameLength` characters; nil when blank.
    public static func cleanName(_ name: String) -> String? {
        var text = ""
        for scalar in name.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                text.unicodeScalars.append(" ")
            } else if !CharacterSet.controlCharacters.contains(scalar) {
                text.unicodeScalars.append(scalar)
            }
        }
        let words = text.split(separator: " ", omittingEmptySubsequences: true)
        guard !words.isEmpty else { return nil }
        return String(words.joined(separator: " ").prefix(maxNameLength))
    }

    private mutating func letter(for agent: UUID) -> String {
        if let known = letters[agent] { return known }
        guard letters.count < Self.maxAgents else { return "?" }
        let new = Self.letter(letters.count)
        letters[agent] = new
        ids[new] = agent
        return new
    }

    /// 0 → "A", 25 → "Z", 26 → "AA" (bijective base 26, like spreadsheet columns).
    public static func letter(_ index: Int) -> String {
        var n = index + 1
        var out = ""
        while n > 0 {
            n -= 1
            out = String(UnicodeScalar(UInt8(65 + n % 26))) + out
            n /= 26
        }
        return out
    }

    public var snapshot: ObserverSnapshot {
        let sorted = cards.values.sorted { $0.updated > $1.updated }.map(named)
        var counts = Dictionary(uniqueKeysWithValues: Self.columns.map { ($0, 0) })
        for card in sorted { counts[card.column, default: 0] += 1 }
        return ObserverSnapshot(columns: Self.columns, counts: counts, cards: sorted, sequence: sequence)
    }
}

// MARK: - Recordings (OB-003)

/// A date range the user shares with viewers for replay. Only the definition is stored; its
/// events are read back from the status outbox (content-free) when the server loads it.
public struct ObserverRecording: Codable, Hashable, Identifiable, Sendable {
    public static let maxCount = 5
    public var id: UUID
    public var name: String
    public var from: Date
    public var to: Date

    public init(id: UUID = UUID(), name: String, from: Date, to: Date) {
        self.id = id
        self.name = name
        self.from = from
        self.to = to
    }

    public var problem: String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.count > 80 { return "Give the recording a name (up to 80 characters)." }
        if to <= from { return "The end must be after the start." }
        return nil
    }
}

/// A recording as served: its cards in event order (each a moment in the replay).
public struct ObserverReplay: Codable, Equatable, Sendable {
    public static let maxFrames = 2000
    public var id: String
    public var name: String
    public var from: Date
    public var to: Date
    public var frames: [ObserverCard]

    /// Folds `events` (oldest first) that fall in the range into frames.
    public init(_ recording: ObserverRecording, events: [StatusEvent], names: [UUID: String] = [:]) {
        id = recording.id.uuidString.lowercased()
        name = recording.name
        from = recording.from
        to = recording.to
        var board = ObserverBoard()
        board.names = names
        frames = events.lazy.filter { $0.timestamp >= recording.from && $0.timestamp <= recording.to }
            .prefix(Self.maxFrames).compactMap { board.apply($0) }
    }
}

public protocol ObserverRecordingStore: Sendable {
    func recordings() async throws -> [ObserverRecording]
    /// Insert or replace; refuses a sixth.
    func save(_ recording: ObserverRecording) async throws
    func delete(id: UUID) async throws
}

// MARK: - Viewer access

/// The viewer code and signed-in viewers. Codes are 12 characters from an alphabet without
/// look-alikes (about 60 bits); sessions are 128-bit tokens kept only as SHA-256 hashes. Five
/// wrong codes in a row lock sign-in for a minute.
public final class ObserverAccess: Sendable {
    public static let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
    public static let maxFailures = 5
    public static let lockout: TimeInterval = 60
    public static let maxSessions = 32

    private struct State {
        var code: String
        var sessions: [String: Date] = [:]  // token hash → created
        var failures = 0
        var lockedUntil: Date?
    }

    private let state: Mutex<State>
    private let now: @Sendable () -> Date

    public init(code: String? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
        state = Mutex(State(code: code ?? Self.newCode()))
    }

    public var code: String { state.withLock { $0.code } }
    public var sessionCount: Int { state.withLock { $0.sessions.count } }

    public static func newCode() -> String {
        String((0..<12).map { _ in alphabet[Int.random(in: 0..<alphabet.count)] })
    }

    /// A new code; every viewer is signed out.
    @discardableResult
    public func rotate() -> String {
        state.withLock { s in
            s.code = Self.newCode()
            s.sessions = [:]
            s.failures = 0
            s.lockedUntil = nil
            return s.code
        }
    }

    public enum SignIn: Equatable, Sendable {
        case token(String)
        case wrongCode
        case locked
    }

    public func signIn(code typed: String) -> SignIn {
        let wanted = typed.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        return state.withLock { s in
            let at = now()
            if let until = s.lockedUntil, at < until { return .locked }
            guard Self.equal(Array(wanted.utf8), Array(s.code.utf8)) else {
                s.failures += 1
                if s.failures >= Self.maxFailures {
                    s.lockedUntil = at.addingTimeInterval(Self.lockout)
                    s.failures = 0
                }
                return .wrongCode
            }
            s.failures = 0
            if s.sessions.count >= Self.maxSessions, let oldest = s.sessions.min(by: { $0.value < $1.value })
            {
                s.sessions[oldest.key] = nil
            }
            let token = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
            s.sessions[Self.hash(token)] = at
            return .token(token)
        }
    }

    public func isSignedIn(_ token: String?) -> Bool {
        guard let token, token.count == 32 else { return false }
        return state.withLock { $0.sessions[Self.hash(token)] != nil }
    }

    public func signOut(_ token: String?) {
        guard let token else { return }
        state.withLock { $0.sessions[Self.hash(token)] = nil }
    }

    static func hash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Constant time for equal lengths.
    static func equal(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

// MARK: - HTTP

public struct ObserverRequest: Equatable, Sendable {
    public var method: String
    public var path: String
    public var headers: [String: String]
    public var body: Data

    public static let maxHeadBytes = 8 * 1024
    public static let maxBodyBytes = 1024

    /// Parses a request head (up to the blank line); nil when malformed or over the limits.
    public static func parse(head: Data) -> ObserverRequest? {
        guard head.count <= maxHeadBytes, let text = String(data: head, encoding: .utf8) else { return nil }
        var lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        lines.removeFirst()
        let parts = first.split(separator: " ")
        guard parts.count == 3, parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0" else { return nil }
        var target = String(parts[1])
        guard target.hasPrefix("/") else { return nil }
        if let q = target.firstIndex(of: "?") { target = String(target[..<q]) }
        var headers: [String: String] = [:]
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard !name.isEmpty, headers[name] == nil else { return nil }  // no duplicates
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return ObserverRequest(method: String(parts[0]), path: target, headers: headers, body: Data())
    }

    public var contentLength: Int? { headers["content-length"].flatMap { Int($0) } }

    public func cookie(_ name: String) -> String? {
        for pair in (headers["cookie"] ?? "").split(separator: ";") {
            let kv = pair.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if kv.count == 2, kv[0] == name { return kv[1] }
        }
        return nil
    }

    /// `code=…` from a form body.
    public var formCode: String? {
        guard let text = String(data: body, encoding: .utf8) else { return nil }
        for pair in text.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2, kv[0] == "code" {
                return String(kv[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding
            }
        }
        return nil
    }
}

public struct ObserverResponse: Equatable, Sendable {
    public var status: Int
    public var reason: String
    public var headers: [(String, String)]
    public var body: Data
    /// /events: the server keeps the connection and streams.
    public var streams = false

    public static func == (a: ObserverResponse, b: ObserverResponse) -> Bool {
        a.status == b.status && a.body == b.body && a.streams == b.streams
            && a.headers.map { "\($0.0):\($0.1)" } == b.headers.map { "\($0.0):\($0.1)" }
    }

    public func header(_ name: String) -> String? {
        headers.first { $0.0.lowercased() == name.lowercased() }?.1
    }

    /// The bytes on the wire (for a stream: the head only).
    public var wire: Data {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        if !streams { head += "Content-Length: \(body.count)\r\nConnection: close\r\n" }
        head += "\r\n"
        return Data(head.utf8) + (streams ? Data() : body)
    }
}

/// Routes and their rules. Every response carries a locked-down policy; a Host other than this
/// server's loopback address is refused (DNS rebinding); only GET, and POST for sign-in/out.
public struct ObserverRoutes: Sendable {
    public static let cookie = "mm_viewer"
    let access: ObserverAccess
    let port: UInt16
    /// D-057: this Mac's own LAN addresses and `.local` name, when LAN access is on (else empty).
    let lanHosts: Set<String>
    let snapshot: @Sendable () -> ObserverSnapshot
    let replays: @Sendable () -> [ObserverReplay]
    /// p7-themes: offered to viewers; `defaultTheme` is preselected (the app's own theme).
    let themes: [ObserverTheme]
    let defaultTheme: String

    public init(
        access: ObserverAccess,
        port: UInt16,
        lanHosts: Set<String> = [],
        snapshot: @escaping @Sendable () -> ObserverSnapshot,
        replays: @escaping @Sendable () -> [ObserverReplay] = { [] },
        themes: [ObserverTheme] = [],
        defaultTheme: String = ""
    ) {
        self.access = access
        self.port = port
        self.lanHosts = Set(lanHosts.map { $0.lowercased() })
        self.snapshot = snapshot
        self.replays = replays
        self.themes = themes
        self.defaultTheme = defaultTheme
    }

    struct ReplayListing: Codable {
        var id: String
        var name: String
        var from: Date
        var to: Date
        var frames: Int
    }

    static let security: [(String, String)] = [
        (
            "Content-Security-Policy",
            "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'"
        ),
        ("X-Content-Type-Options", "nosniff"),
        // same-origin, not no-referrer: with no-referrer, browsers send `Origin: null` on the
        // sign-in form and the origin check would refuse every real browser (found in one).
        ("Referrer-Policy", "same-origin"),
        ("Cache-Control", "no-store"),
        ("X-Frame-Options", "DENY"),
    ]

    public static func respond(
        _ status: Int,
        _ reason: String,
        type: String,
        _ body: String,
        extra: [(String, String)] = []
    )
        -> ObserverResponse
    {
        ObserverResponse(
            status: status,
            reason: reason,
            headers: [("Content-Type", type)] + security + extra,
            body: Data(body.utf8)
        )
    }

    /// The Host header must name this server (DNS rebinding): loopback always, and with LAN access
    /// on, only this Mac's own LAN addresses and `.local` name, each with the port.
    var allowedHosts: Set<String> {
        Set(["127.0.0.1", "localhost"].map { "\($0):\(port)" } + lanHosts.map { "\($0):\(port)" })
    }

    public func handle(_ request: ObserverRequest) -> ObserverResponse {
        guard let host = request.headers["host"]?.lowercased(), allowedHosts.contains(host) else {
            return Self.respond(421, "Misdirected Request", type: "text/plain; charset=utf-8", "Wrong host.")
        }
        let token = request.cookie(Self.cookie)
        let signedIn = access.isSignedIn(token)
        switch (request.method, request.path) {
        case ("GET", "/"):
            return Self.respond(
                200,
                "OK",
                type: "text/html; charset=utf-8",
                signedIn
                    ? ObserverPage.board(themes: themes, defaultTheme: defaultTheme)
                    : ObserverPage.signIn(message: nil)
            )
        case ("GET", "/observer.css"):
            return Self.respond(200, "OK", type: "text/css; charset=utf-8", ObserverPage.css(themes: themes))
        case ("GET", "/observer.js"):
            return Self.respond(200, "OK", type: "text/javascript; charset=utf-8", ObserverPage.js)
        case ("POST", "/signin"):
            // A cross-site form can't post here: SameSite cookies aside, the Origin must be ours.
            if let origin = request.headers["origin"],
                !allowedHosts.contains(where: { origin == "http://\($0)" })
            {
                return Self.respond(403, "Forbidden", type: "text/plain; charset=utf-8", "Wrong origin.")
            }
            switch access.signIn(code: request.formCode ?? "") {
            case .token(let new):
                return Self.respond(
                    303,
                    "See Other",
                    type: "text/plain; charset=utf-8",
                    "",
                    extra: [
                        ("Location", "/"),
                        ("Set-Cookie", "\(Self.cookie)=\(new); Path=/; HttpOnly; SameSite=Strict"),
                    ]
                )
            case .wrongCode:
                return Self.respond(
                    401,
                    "Unauthorized",
                    type: "text/html; charset=utf-8",
                    ObserverPage.signIn(message: "That code isn't right.")
                )
            case .locked:
                return Self.respond(
                    429,
                    "Too Many Requests",
                    type: "text/html; charset=utf-8",
                    ObserverPage.signIn(message: "Too many tries. Wait a minute.")
                )
            }
        case ("POST", "/signout"):
            access.signOut(token)
            return Self.respond(
                303,
                "See Other",
                type: "text/plain; charset=utf-8",
                "",
                extra: [
                    ("Location", "/"),
                    ("Set-Cookie", "\(Self.cookie)=; Path=/; Max-Age=0; HttpOnly; SameSite=Strict"),
                ]
            )
        case ("GET", "/snapshot"), ("GET", "/events"):
            guard signedIn else {
                return Self.respond(401, "Unauthorized", type: "text/plain; charset=utf-8", "Sign in first.")
            }
            if request.path == "/events" {
                var response = Self.respond(200, "OK", type: "text/event-stream", "")
                response.streams = true
                return response
            }
            let json =
                (try? Self.encoder.encode(snapshot())).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            return Self.respond(200, "OK", type: "application/json", json)
        case ("GET", "/recordings"):
            guard signedIn else {
                return Self.respond(401, "Unauthorized", type: "text/plain; charset=utf-8", "Sign in first.")
            }
            let list = replays().map {
                ReplayListing(id: $0.id, name: $0.name, from: $0.from, to: $0.to, frames: $0.frames.count)
            }
            return Self.respond(200, "OK", type: "application/json", Self.json(list))
        case ("GET", let path) where path.hasPrefix("/recordings/"):
            guard signedIn else {
                return Self.respond(401, "Unauthorized", type: "text/plain; charset=utf-8", "Sign in first.")
            }
            let id = String(path.dropFirst("/recordings/".count))
            guard let replay = replays().first(where: { $0.id == id }) else {
                return Self.respond(404, "Not Found", type: "text/plain; charset=utf-8", "Not found.")
            }
            return Self.respond(200, "OK", type: "application/json", Self.json(replay))
        case (_, "/"), (_, "/snapshot"), (_, "/events"), (_, "/signin"), (_, "/signout"):
            return Self.respond(405, "Method Not Allowed", type: "text/plain; charset=utf-8", "Not allowed.")
        default:
            return Self.respond(404, "Not Found", type: "text/plain; charset=utf-8", "Not found.")
        }
    }

    static func json(_ value: some Encodable) -> String {
        (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    public static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    /// One Server-Sent Event.
    public static func event(_ name: String, _ value: some Encodable) -> Data {
        let json = (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return Data("event: \(name)\ndata: \(json)\n\n".utf8)
    }
}
