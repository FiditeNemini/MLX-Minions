import Foundation
import MinionsCore
import Synchronization
import Testing

@testable import MinionsEngine

// p7-observer slice 1 (OB-002, ST-008, D-052).

private func event(
    _ task: UUID,
    _ state: TaskState,
    seq: UInt64,
    at: TimeInterval = 0,
    agent: UUID = UUID(),
    kind: StatusEventKind? = nil,
    reason: WaitReason? = nil
) -> StatusEvent {
    StatusEvent(
        sequence: seq,
        taskID: task,
        agentID: agent,
        event: kind,
        state: state,
        reason: reason,
        timestamp: Date(timeIntervalSince1970: at)
    )
}

private func request(
    _ method: String,
    _ path: String,
    host: String = "127.0.0.1:4000",
    cookie: String? = nil,
    extra: String = ""
)
    -> ObserverRequest
{
    var head = "\(method) \(path) HTTP/1.1\r\nHost: \(host)\r\n"
    if let cookie { head += "Cookie: mm_viewer=\(cookie)\r\n" }
    head += extra + "\r\n"
    return ObserverRequest.parse(head: Data(head.utf8))!
}

@Suite struct ObserverBoardTests {
    @Test func eventsMoveCardsAndOldOnesAreIgnored() {
        var board = ObserverBoard()
        let a = UUID()
        board.apply(event(a, .queued, seq: 1))
        board.apply(event(a, .running, seq: 2, at: 5))
        #expect(board.apply(event(a, .queued, seq: 1)) == nil)
        let snap = board.snapshot
        #expect(snap.counts["running"] == 1 && snap.counts["queued"] == 0)
        #expect(snap.cards.first?.id == a.uuidString.lowercased())
        #expect(snap.sequence == 2)
        // Time to finish runs from when the board first saw the task.
        #expect(snap.cards.first?.created == Date(timeIntervalSince1970: 0))
        #expect(snap.cards.first?.updated == Date(timeIntervalSince1970: 5))
    }

    @Test func theSnapshotIsContentFree() throws {
        var board = ObserverBoard()
        let agent = UUID()
        board.apply(event(UUID(), .completed, seq: 1, agent: agent))
        let json = String(decoding: try ObserverRoutes.encoder.encode(board.snapshot), as: UTF8.self)
        for key in ["request", "title", "answer", "agentID", "agentName"] { #expect(!json.contains(key)) }
        // D-060: an agent is a letter, never its id.
        #expect(!json.lowercased().contains(agent.uuidString.lowercased()))
    }

    // D-061 (user, 24 Nov): agent names are shown when the user allows it; the letter stays the key.
    @Test func namesAreAttachedWhenGivenAndFollowRenames() throws {
        var board = ObserverBoard()
        let coder = UUID()
        board.names = [coder: "Coder"]
        let applied = board.apply(event(UUID(), .running, seq: 1, agent: coder))
        let card = try #require(applied)
        #expect(card.agent == "A" && card.agentName == "Coder")
        board.names = [coder: "Builder"]
        #expect(board.snapshot.cards.first?.agentName == "Builder")
        board.names = [:]
        #expect(board.snapshot.cards.first?.agentName == nil)
        #expect(board.snapshot.cards.first?.agent == "A")
    }

    @Test func namesAreCleanedBeforeViewersSeeThem() {
        #expect(ObserverBoard.cleanName("  Code\u{0}r\n Bot\t ") == "Coder Bot")
        #expect(
            ObserverBoard.cleanName(String(repeating: "x", count: 200))?.count == ObserverBoard.maxNameLength
        )
        #expect(ObserverBoard.cleanName(" \n ") == nil)
        #expect(ObserverBoard.cleanName("Ünïcødé ✓") == "Ünïcødé ✓")
    }

    @Test func aReplayCarriesTheNamesItWasGiven() {
        let agent = UUID()
        let replay = ObserverReplay(
            ObserverRecording(
                name: "R",
                from: Date(timeIntervalSince1970: 0),
                to: Date(timeIntervalSince1970: 9)
            ),
            events: [event(UUID(), .queued, seq: 1, at: 1, agent: agent)],
            names: [agent: "Tester"]
        )
        #expect(replay.frames.first?.agentName == "Tester")
    }

    // p7-map (OB-002, D-060): agents are pseudonymous letters, by first appearance on this board.
    @Test func agentsGetLettersInOrderOfFirstAppearance() {
        var board = ObserverBoard()
        let x = UUID()
        let y = UUID()
        #expect(board.apply(event(UUID(), .queued, seq: 1, agent: y))?.agent == "A")
        #expect(board.apply(event(UUID(), .queued, seq: 2, agent: x))?.agent == "B")
        #expect(board.apply(event(UUID(), .running, seq: 3, agent: y))?.agent == "A")
    }

    @Test func lettersGoOnPastZ() {
        #expect(ObserverBoard.letter(0) == "A")
        #expect(ObserverBoard.letter(25) == "Z")
        #expect(ObserverBoard.letter(26) == "AA")
        #expect(ObserverBoard.letter(27) == "AB")
        #expect(ObserverBoard.letter(26 * 27) == "AAA")
    }

    @Test func aReplayLettersItsOwnAgents() {
        let late = UUID()
        let events = [
            event(UUID(), .queued, seq: 1, at: 1, agent: UUID()),
            event(UUID(), .queued, seq: 2, at: 20, agent: late),
        ]
        let replay = ObserverReplay(
            ObserverRecording(
                name: "R",
                from: Date(timeIntervalSince1970: 10),
                to: Date(timeIntervalSince1970: 30)
            ),
            events: events
        )
        // The first agent outside the range doesn't use up a letter.
        #expect(replay.frames.map(\.agent) == ["A"])
    }

    @Test func cardsSayWhatAWaitingTaskWaitsFor() {
        var board = ObserverBoard()
        let t = UUID()
        #expect(board.apply(event(t, .waiting, seq: 1, kind: .question, reason: .user))?.waitingOn == "user")
        #expect(board.apply(event(t, .running, seq: 2, kind: .answered))?.waitingOn == nil)
    }

    @Test func theMapScriptBuildsWithoutMarkupSinks() {
        for sink in [
            "innerHTML", "outerHTML", "insertAdjacentHTML", "eval(", "new Function", "setAttribute(\"style\"",
            "document.write",
        ] {
            #expect(!ObserverPage.js.contains(sink), "\(sink)")
        }
        #expect(ObserverPage.board(themes: [], defaultTheme: "").contains("id=\"map\""))
        // p7-layouts: Minions' four arrangements (ours: Columns, Orbit, Noir, Transit).
        let page = ObserverPage.board(themes: [], defaultTheme: "")
        for layout in ["columns", "orbit", "noir", "transit"] {
            #expect(page.contains("<option value=\"\(layout)\">"), "\(layout)")
            #expect(ObserverPage.js.contains("\"\(layout)\""), "\(layout)")
        }
    }
}

@Suite struct ObserverAccessTests {
    @Test func codesSignInAndRotationSignsEveryoneOut() throws {
        let access = ObserverAccess(code: "ABCDEFGHJKLM")
        guard case .token(let token) = access.signIn(code: "abcd-efgh jklm") else {
            Issue.record("no token")
            return
        }
        #expect(access.isSignedIn(token))
        #expect(!access.isSignedIn(String(repeating: "0", count: 32)))
        let new = access.rotate()
        #expect(new != "ABCDEFGHJKLM" && new.count == 12)
        #expect(!access.isSignedIn(token))
    }

    @Test func fiveWrongCodesLockSignInForAMinute() {
        let clock = Mutex(Date(timeIntervalSince1970: 0))
        let access = ObserverAccess(code: "ABCDEFGHJKLM", now: { clock.withLock { $0 } })
        for _ in 0..<5 { #expect(access.signIn(code: "WRONG") == .wrongCode) }
        #expect(access.signIn(code: "ABCDEFGHJKLM") == .locked)
        clock.withLock { $0 += 61 }
        if case .token = access.signIn(code: "ABCDEFGHJKLM") {} else { Issue.record("expected a token") }
    }

    @Test func signOutEndsTheSession() {
        let access = ObserverAccess(code: "ABCDEFGHJKLM")
        guard case .token(let token) = access.signIn(code: "ABCDEFGHJKLM") else { return }
        access.signOut(token)
        #expect(!access.isSignedIn(token) && access.sessionCount == 0)
    }
}

@Suite struct ObserverRoutesTests {
    let access = ObserverAccess(code: "ABCDEFGHJKLM")
    var routes: ObserverRoutes {
        ObserverRoutes(access: access, port: 4000, snapshot: { ObserverBoard().snapshot })
    }

    @Test func requestsAreParsedStrictly() {
        #expect(
            ObserverRequest.parse(head: Data("GET /x?y=1 HTTP/1.1\r\nHost: a\r\n\r\n".utf8))?.path == "/x"
        )
        for bad in [
            "GET x HTTP/1.1\r\n\r\n", "GET / HTTP/2\r\n\r\n", "GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n",
            "GET / HTTP/1.1\r\nnocolon\r\n\r\n",
        ] {
            #expect(ObserverRequest.parse(head: Data(bad.utf8)) == nil, "\(bad)")
        }
    }

    @Test func anotherHostIsRefused() {
        #expect(routes.handle(request("GET", "/", host: "evil.example:4000")).status == 421)
        #expect(routes.handle(request("GET", "/", host: "127.0.0.1:4001")).status == 421)
        #expect(routes.handle(request("GET", "/", host: "localhost:4000")).status == 200)
    }

    // D-057: with LAN access on, this Mac's own LAN names are accepted too, and nothing else.
    @Test func lanHostsAreAcceptedOnlyWhenListed() {
        let lan = ObserverRoutes(
            access: access,
            port: 4000,
            lanHosts: ["192.168.1.20", "Studio.local"],
            snapshot: { ObserverBoard().snapshot }
        )
        #expect(lan.handle(request("GET", "/", host: "192.168.1.20:4000")).status == 200)
        #expect(lan.handle(request("GET", "/", host: "studio.local:4000")).status == 200)
        #expect(lan.handle(request("GET", "/", host: "192.168.1.21:4000")).status == 421)
        #expect(lan.handle(request("GET", "/", host: "evil.example:4000")).status == 421)
        #expect(routes.handle(request("GET", "/", host: "192.168.1.20:4000")).status == 421)
        // A sign-in form posted from the LAN address is ours; one from elsewhere is not.
        var post = request("POST", "/signin", host: "192.168.1.20:4000")
        post.headers["origin"] = "http://192.168.1.20:4000"
        #expect(lan.handle(post).status != 403)
        post.headers["origin"] = "http://evil.example"
        #expect(lan.handle(post).status == 403)
    }

    @Test func signedOutViewersSeeOnlyTheSignInPage() {
        let home = routes.handle(request("GET", "/"))
        #expect(String(decoding: home.body, as: UTF8.self).contains("viewer code"))
        #expect(routes.handle(request("GET", "/snapshot")).status == 401)
        #expect(routes.handle(request("GET", "/events")).status == 401)
        #expect(home.header("Content-Security-Policy")?.contains("default-src 'none'") == true)
        #expect(home.header("X-Frame-Options") == "DENY")
        // Browsers send the real Origin on our own form only with a same-origin policy.
        #expect(home.header("Referrer-Policy") == "same-origin")
    }

    @Test func signingInSetsAStrictCookieAndOpensTheBoard() throws {
        var post = request(
            "POST",
            "/signin",
            extra: "Origin: http://127.0.0.1:4000\r\nContent-Length: 17\r\n"
        )
        post.body = Data("code=ABCDEFGHJKLM".utf8)
        let signed = routes.handle(post)
        #expect(signed.status == 303)
        let cookie = try #require(signed.header("Set-Cookie"))
        #expect(cookie.contains("HttpOnly") && cookie.contains("SameSite=Strict"))
        let token = String(cookie.split(separator: ";")[0].dropFirst("mm_viewer=".count))
        #expect(routes.handle(request("GET", "/snapshot", cookie: token)).status == 200)
        let events = routes.handle(request("GET", "/events", cookie: token))
        #expect(events.streams && events.header("Content-Type") == "text/event-stream")
        #expect(
            String(decoding: routes.handle(request("GET", "/", cookie: token)).body, as: UTF8.self).contains(
                "observer.js"
            )
        )
    }

    @Test func aCrossSiteSignInAndWrongMethodsAreRefused() {
        var post = request("POST", "/signin", extra: "Origin: http://evil.example\r\n")
        post.body = Data("code=ABCDEFGHJKLM".utf8)
        #expect(routes.handle(post).status == 403)
        var wrong = request("POST", "/signin")
        wrong.body = Data("code=NOPE".utf8)
        #expect(routes.handle(wrong).status == 401)
        #expect(routes.handle(request("DELETE", "/")).status == 405)
        #expect(routes.handle(request("GET", "/etc/passwd")).status == 404)
    }

    @Test func eventsAreServerSentEventFrames() {
        let frame = String(decoding: ObserverRoutes.event("ping", ["n": 1]), as: UTF8.self)
        #expect(frame == "event: ping\ndata: {\"n\":1}\n\n")
    }
}

// OB-003: recordings replay the content-free events in a range.
@Suite struct ObserverReplayTests {
    @Test func aReplayHoldsOnlyTheRangesEventsInOrder() {
        let a = UUID()
        let events = [
            event(a, .queued, seq: 1, at: 10), event(a, .running, seq: 2, at: 20),
            event(a, .completed, seq: 3, at: 30),
            event(UUID(), .queued, seq: 4, at: 100),
        ]
        let recording = ObserverRecording(
            name: "Morning",
            from: Date(timeIntervalSince1970: 15),
            to: Date(timeIntervalSince1970: 50)
        )
        let replay = ObserverReplay(recording, events: events)
        #expect(replay.frames.map(\.column) == ["running", "completed"])
        #expect(recording.problem == nil)
        #expect(ObserverRecording(name: " ", from: .now, to: .now).problem != nil)
    }

    @Test func recordingsAreServedOnlyToSignedInViewers() throws {
        let access = ObserverAccess(code: "ABCDEFGHJKLM")
        let replay = ObserverReplay(
            ObserverRecording(name: "R", from: .distantPast, to: .distantFuture),
            events: []
        )
        let routes = ObserverRoutes(
            access: access,
            port: 4000,
            snapshot: { ObserverBoard().snapshot },
            replays: { [replay] }
        )
        #expect(routes.handle(request("GET", "/recordings")).status == 401)
        guard case .token(let token) = access.signIn(code: "ABCDEFGHJKLM") else { return }
        let list = routes.handle(request("GET", "/recordings", cookie: token))
        #expect(list.status == 200 && String(decoding: list.body, as: UTF8.self).contains("\"frames\":0"))
        #expect(routes.handle(request("GET", "/recordings/\(replay.id)", cookie: token)).status == 200)
        #expect(routes.handle(request("GET", "/recordings/nope", cookie: token)).status == 404)
    }
}

@Suite struct ObserverDemoTests {
    // p7-map: the fixture exercises every map path once and ends with nothing left running.
    @Test func oneRunCoversEveryPathAndSettles() {
        let steps = ObserverDemo.run(start: Date(timeIntervalSince1970: 0))
        var board = ObserverBoard()
        var seq: UInt64 = 0
        for step in steps {
            seq += 1
            var event = step.event
            event.sequence = seq
            board.apply(event)
        }
        let snap = board.snapshot
        #expect(Set(snap.cards.map(\.agent)) == ["A", "B", "C"])
        #expect(snap.cards.filter { $0.parent != nil }.count == 2)
        #expect(snap.counts["completed"] == 2 && snap.counts["failed"] == 1 && snap.counts["cancelled"] == 1)
        #expect(snap.counts["running"] == 0 && snap.counts["waiting"] == 0 && snap.counts["queued"] == 0)
        let kinds = Set(steps.map(\.event.event))
        for kind: StatusEventKind in [
            .queued, .started, .tool, .toolResult, .question, .answered, .artifactStaged, .applied, .finished,
            .waiting,
        ] {
            #expect(kinds.contains(kind), "\(kind)")
        }
        // Timestamps follow the delays.
        #expect(steps.last!.event.timestamp == Date(timeIntervalSince1970: steps.map(\.delay).reduce(0, +)))
    }
}

@Suite struct ObserverThemeTests {
    private let moss = ObserverTheme(
        id: "moss",
        name: "Moss",
        light: .init(
            canvas: "#F6F7F2",
            surface: "#FFFFFF",
            stroke: "#26332A1F",
            text: "#26332A",
            accent: "#527347"
        ),
        dark: .init(
            canvas: "#111813",
            surface: "#161D18",
            stroke: "#EAF0E21F",
            text: "#EAF0E2",
            accent: "#67904F"
        )
    )

    // p7-themes: only strict hex colours and simple ids reach the stylesheet (no CSS injection).
    @Test func onlyStrictColoursAndIdsAreAccepted() {
        #expect(moss.isValid)
        var bad = moss
        bad.light?.accent = "red; } body { display:none"
        #expect(!bad.isValid)
        var badID = moss
        badID.id = "moss\"] , *"
        #expect(!badID.isValid)
        #expect(!ObserverTheme(id: "x", name: "X", light: nil, dark: nil).isValid)
    }

    @Test func theStylesheetHasEachThemeInEachMode() {
        let css = ObserverPage.css(themes: [moss])
        #expect(css.contains("[data-theme=\"moss\"]"))
        #expect(css.contains("[data-mode=\"dark\"]"))
        #expect(css.contains("prefers-color-scheme: dark"))
        #expect(css.contains("#67904F"))
    }

    @Test func aOneAppearanceThemeKeepsItsSchemeInEveryMode() {
        let night = ObserverTheme(id: "night", name: "Night", light: nil, dark: moss.dark)
        let css = ObserverPage.css(themes: [night])
        #expect(!css.contains("[data-theme=\"night\"] { color-scheme: light"))
        #expect(!css.contains("[data-theme=\"night\"][data-mode=\"light\"] { color-scheme: light"))
    }

    @Test func invalidThemesAreLeftOutOfThePage() {
        var bad = moss
        bad.id = "evil"
        bad.dark?.text = "url(x)"
        let css = ObserverPage.css(themes: [moss, bad])
        #expect(!css.contains("evil") && !css.contains("url("))
        let page = ObserverPage.board(themes: [moss, bad], defaultTheme: "moss")
        #expect(page.contains("<option value=\"moss\">Moss</option>") && !page.contains("evil"))
    }

    @Test func themeNamesAreEscapedInThePicker() {
        var odd = moss
        odd.id = "odd"
        odd.name = "<b>Odd</b>"
        let page = ObserverPage.board(themes: [odd], defaultTheme: "odd")
        #expect(page.contains("&lt;b&gt;Odd&lt;/b&gt;") && !page.contains("<b>Odd"))
        #expect(page.contains("data-theme=\"odd\""))
    }
}
