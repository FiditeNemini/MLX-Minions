import CoreGraphics
import Foundation
import ImageIO
import MinionsCore
import MinionsEngine
import MinionsStore
import Testing

// ST-004 (p5-contract): web_search and web_fetch behind their grants and the app-wide web switch,
// on the scripted `StubWeb`. The real proxy and WebKit fetcher are covered by their own tests.

private struct WebRig {
    let stores: EngineStores
    let agent: AgentProfile
    let web: StubWeb
    let sessions: WebSessions

    static func make(enabled: Bool = true, web: StubWeb = StubWeb()) async throws -> WebRig {
        let stores = try MinionsStores.inMemory()
        let agent = AgentProfile(
            name: "Scout",
            instructions: "Be brief.",
            allowedCapabilities: [.webSearch, .webFetch]
        )
        try await stores.agents.saveAgent(agent)
        let sessions = WebSessions(fetcher: web, audit: stores.audit)
        await sessions.setEnabled(enabled)
        return WebRig(stores: stores, agent: agent, web: web, sessions: sessions)
    }

    var registry: ToolRegistry { ToolRegistry(WebTools.all(sessions: sessions, audit: stores.audit)) }

    func task(grants: Set<Capability> = [.webSearch, .webFetch]) async throws -> TaskRecord {
        try await stores.lifecycle.create(
            NewTask(agentID: agent.id, request: "look it up", grants: grants),
            by: .user
        )
    }

    func call(_ name: String, _ args: String, _ task: TaskRecord) async throws -> ToolOutcome {
        try await registry.run(
            ToolCall(id: "c", name: name, argumentsJSON: args),
            context: ToolContext(task: task, agent: agent)
        )
    }

    func webAudit(_ task: TaskRecord) async throws -> [AuditEntry] {
        try await stores.audit.entries(
            matching: AuditFilter(taskID: task.id, action: .webRequest),
            before: nil,
            limit: 100
        )
    }
}

private func text(_ outcome: ToolOutcome) -> String {
    switch outcome {
    case .result(let text), .failure(let text): text
    case .askUser(let question): question
    case .image(let text, _): text
    }
}

private func isFailure(_ outcome: ToolOutcome) -> Bool {
    if case .failure = outcome { return true }
    return false
}

private func json(_ outcome: ToolOutcome) throws -> [String: Any] {
    let data = Data(text(outcome).utf8)
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

@Suite struct WebInputTests {
    @Test func queryIsTrimmedBoundedAndItsLimitClamped() throws {
        let query = try WebQuery("  rust language  ")
        #expect(query.text == "rust language")
        #expect(query.limit == WebQuery.defaultLimit)
        #expect(try WebQuery("x", limit: 50).limit == WebQuery.maxLimit)
        #expect(try WebQuery("x", limit: 0).limit == 1)
        #expect(throws: WebInputError.emptyQuery) { try WebQuery("   ") }
        #expect(throws: WebInputError.queryTooLong(limit: WebQuery.maxBytes)) {
            try WebQuery(String(repeating: "é", count: 201))
        }
        #expect(throws: WebInputError.invalidCharacter) { try WebQuery("a\u{0}b") }
    }

    @Test func urlMustBeAPublicHTTPAddressWithoutCredentials() throws {
        #expect(try WebURL("https://example.com/a?b=1#top").url.absoluteString == "https://example.com/a?b=1")
        #expect(try WebURL(" HTTP://Example.com ").url.scheme == "http")
        for bad in [
            "ftp://example.com/", "file:///etc/passwd", "javascript:alert(1)", "example.com",
            "https://", "https://user:pw@example.com/", "https://user@example.com/",
            "https://exa mple.com/", "https://example.com/\u{0}", "data:text/html,hi",
            "https://example.com/" + String(repeating: "a", count: WebURL.maxBytes),
        ] {
            #expect(throws: WebInputError.self, "\(bad.prefix(40))") { try WebURL(bad) }
        }
    }
}

@Suite struct WebToolsTests {
    @Test func toolsAreOfferedOnlyWithTheirGrant() async throws {
        let rig = try await WebRig.make()
        let none = try await rig.task(grants: [])
        #expect(rig.registry.specs(for: ToolContext(task: none, agent: rig.agent)).isEmpty)
        let searchOnly = try await rig.task(grants: [.webSearch])
        #expect(
            rig.registry.specs(for: ToolContext(task: searchOnly, agent: rig.agent)).map(\.name) == [
                "web_search"
            ]
        )
        let refused = try await rig.call("web_fetch", #"{"url":"https://example.com"}"#, searchOnly)
        #expect(isFailure(refused))
        #expect(rig.web.opened == 0)
    }

    @Test func schemasAreClosedAndNameTheirLimits() throws {
        for name in ["web_search", "web_fetch"] {
            let spec = BuiltinTools.spec(name)
            let schema = try #require(
                try JSONSerialization.jsonObject(with: Data(spec.parametersJSONSchema.utf8)) as? [String: Any]
            )
            #expect(schema["additionalProperties"] as? Bool == false, "\(name)")
        }
        #expect(BuiltinTools.spec("web_search").parametersJSONSchema.contains(#""maximum":8"#))
        #expect(BuiltinTools.spec("web_search").requires == .webSearch)
        #expect(BuiltinTools.spec("web_fetch").requires == .webFetch)
    }

    @Test func switchedOffFailsClosedAndIsAudited() async throws {
        let rig = try await WebRig.make(enabled: false)
        let task = try await rig.task()
        let outcome = try await rig.call("web_fetch", #"{"url":"https://example.com/"}"#, task)
        #expect(isFailure(outcome))
        #expect(text(outcome).contains("switched off"))
        #expect(rig.web.opened == 0)
        let entries = try await rig.webAudit(task)
        #expect(entries.count == 1)
        #expect(entries.first?.outcome == .denied)
        #expect(entries.first?.detail.values["url"] == .string("https://example.com/"))
        #expect(entries.first?.detail.values["reason"] == .string("web_off"))
    }

    @Test func searchReturnsBoundedUntrustedResults() async throws {
        let many = (1...12).map {
            WebResult(
                title: String(repeating: "t", count: 300),
                url: URL(string: "https://site\($0).example/")!,
                snippet: String(repeating: "s", count: 900)
            )
        }
        let rig = try await WebRig.make(web: StubWeb(results: many))
        let task = try await rig.task()
        let outcome = try await rig.call("web_search", #"{"query":"wellington cable car","limit":3}"#, task)
        let body = try json(outcome)
        let results = try #require(body["results"] as? [[String: Any]])
        #expect(results.count == 3)
        #expect((results[0]["title"] as? String)?.count == 200)
        #expect((results[0]["snippet"] as? String)?.count == 500)
        #expect(results[0]["url"] as? String == "https://site1.example/")
        #expect((body["notice"] as? String)?.contains("untrusted") == true)
        #expect(rig.web.queries == [try WebQuery("wellington cable car", limit: 3)])
        let entry = try #require(try await rig.webAudit(task).first)
        #expect(entry.outcome == .ok)
        #expect(entry.detail.values["tool"] == .string("web_search"))
        #expect(entry.detail.values["query"] == .string("wellington cable car"))
        #expect(entry.detail.values["results"] == .int(3))
        // D-031: the audit names the provider that answered.
        #expect(entry.detail.values["provider"] == .string("stub"))
    }

    @Test func fetchReturnsTheFinalURLAndClipsContent() async throws {
        let long = String(repeating: "word ", count: 6000)
        let page = WebPage(
            url: URL(string: "https://www.example.com/home")!,
            title: "Example Domain",
            markdown: long,
            status: 200
        )
        let rig = try await WebRig.make(web: StubWeb(pages: ["https://example.com/": page]))
        let task = try await rig.task()
        let body = try json(try await rig.call("web_fetch", #"{"url":"https://example.com/#x"}"#, task))
        #expect(body["source"] as? String == "https://www.example.com/home")
        #expect(body["title"] as? String == "Example Domain")
        #expect(body["status"] as? Int == 200)
        #expect((body["content"] as? String)?.count == WebTools.maxContentCharacters)
        #expect(body["truncated"] as? Bool == true)
        #expect((body["notice"] as? String)?.contains("untrusted") == true)
        let entry = try #require(try await rig.webAudit(task).first)
        #expect(entry.detail.values["url"] == .string("https://example.com/"))
        #expect(entry.detail.values["final_url"] == .string("https://www.example.com/home"))
    }

    // D-056: onion sites need the Onion grant; the controller refuses before the backend sees
    // the URL, onion results are dropped from search without it, and onion pages are labelled.
    @Test func onionSitesNeedTheOnionGrantAndAreLabelled() async throws {
        let onion = "http://2gzyxa5ihm7nsggfxnu52rck2vv4rvmdlkiu3zzui5du4xyclen53wid.onion/"
        let page = WebPage(url: URL(string: onion)!, title: "Tor", markdown: "hello", status: 200)
        let results = [
            WebResult(title: "Clear", url: URL(string: "https://example.com/")!, snippet: "a"),
            WebResult(title: "Onion", url: URL(string: onion)!, snippet: "b"),
        ]
        let rig = try await WebRig.make(web: StubWeb(results: results, pages: [onion: page]))

        let plain = try await rig.task()
        let refused = try await rig.call("web_fetch", #"{"url":"\#(onion)"}"#, plain)
        #expect(isFailure(refused))
        #expect(text(refused).contains("Onion grant"))
        let entry = try #require(try await rig.webAudit(plain).first)
        #expect(entry.outcome == .denied)
        #expect(entry.detail.values["reason"] == .string("onion_not_granted"))
        let searched = try json(try await rig.call("web_search", #"{"query":"tor"}"#, plain))
        #expect((searched["results"] as? [[String: Any]])?.map { $0["title"] as? String } == ["Clear"])

        let granted = try await rig.task(grants: [.webSearch, .webFetch, .webOnion])
        let body = try json(try await rig.call("web_fetch", #"{"url":"\#(onion)"}"#, granted))
        #expect((body["notice"] as? String)?.contains("through Tor") == true)
        #expect(try await rig.webAudit(granted).first?.detail.values["via"] == .string("tor-onion"))
        let both = try json(try await rig.call("web_search", #"{"query":"tor"}"#, granted))
        #expect((both["results"] as? [[String: Any]])?.count == 2)
    }

    @Test func badArgumentsNeverReachTheWeb() async throws {
        let rig = try await WebRig.make()
        let task = try await rig.task()
        for (tool, args) in [
            ("web_fetch", #"{"url":"file:///etc/passwd"}"#),
            ("web_fetch", #"{"url":"https://example.com","headers":{}}"#),
            ("web_fetch", #"{"address":"https://example.com"}"#),
            ("web_search", #"{"query":""}"#),
            ("web_search", #"{"query":"x","limit":"5"}"#),
        ] {
            #expect(isFailure(try await rig.call(tool, args, task)), "\(args)")
        }
        #expect(rig.web.opened == 0)
    }

    @Test func aWebFailureIsTextTheAgentCanActOn() async throws {
        let rig = try await WebRig.make(web: StubWeb(failure: .refused("private_address")))
        let task = try await rig.task()
        let outcome = try await rig.call("web_fetch", #"{"url":"http://10.0.0.1/"}"#, task)
        #expect(isFailure(outcome))
        #expect(text(outcome).contains("not a public"))
        let entry = try #require(try await rig.webAudit(task).first)
        #expect(entry.outcome == .denied)
        #expect(entry.detail.values["reason"] == .string("private_address"))
    }

    @Test func oneSessionPerTaskAndSwitchingOffClosesThem() async throws {
        let rig = try await WebRig.make(
            web: StubWeb(pages: [
                "https://example.com/": .init(
                    url: URL(string: "https://example.com/")!,
                    title: "E",
                    markdown: "x",
                    status: 200
                )
            ])
        )
        let task = try await rig.task()
        _ = try await rig.call("web_fetch", #"{"url":"https://example.com/"}"#, task)
        _ = try await rig.call("web_search", #"{"query":"x"}"#, task)
        #expect(rig.web.opened == 1)
        #expect(rig.web.auditGiven == 1)
        await rig.sessions.setEnabled(false)
        #expect(rig.web.closed == 1)
        // Off also tells the backend to stop outright (the proxy stops listening).
        #expect(rig.web.stopped == 1)
        #expect(await rig.sessions.isEnabled == false)
    }
}

@Suite struct WebLifecycleTests {
    @Test func theTasksWebSessionClosesWhenItRests() async throws {
        let rig = try await WebRig.make(web: StubWeb(results: []))
        let task = try await rig.task()
        let model = LoopScriptModel([
            callTurn("web_search", args: #"{"query":"x"}"#),
            answerTurn("nothing found"),
        ])
        let loop = AgentLoop(
            stores: rig.stores,
            model: model,
            tools: rig.registry,
            webSessions: rig.sessions
        )
        let done = try await loop.run(taskID: task.id)
        #expect(done.state == .completed)
        #expect(rig.web.opened == 1)
        #expect(rig.web.closed == 1)
    }

    @Test func aWebGrantIsRefusedAtSubmitWhileTheSwitchIsOff() async throws {
        let rig = try await WebRig.make(enabled: false)
        let loop = AgentLoop(
            stores: rig.stores,
            model: LoopScriptModel([]),
            tools: rig.registry,
            webSessions: rig.sessions
        )
        let queue = TaskQueue(loop: loop)
        await #expect(throws: TaskStoreError.self) {
            try await queue.submit(NewTask(agentID: rig.agent.id, request: "x", grants: [.webFetch]))
        }
        await rig.sessions.setEnabled(true)
        let task = try await queue.submit(NewTask(agentID: rig.agent.id, request: "x", grants: [.webFetch]))
        #expect(task.grants == [.webFetch])
        // A loop with no web sessions at all can never hold a web grant.
        let bare = TaskQueue(
            loop: AgentLoop(stores: rig.stores, model: LoopScriptModel([]), tools: rig.registry)
        )
        await #expect(throws: TaskStoreError.self) {
            try await bare.submit(NewTask(agentID: rig.agent.id, request: "x", grants: [.webSearch]))
        }
    }

    @Test func webRequestAuditActionKeepsItsRawValue() {
        #expect(AuditAction.webRequest.rawValue == "web_request")
    }
}

// rt-006 (D-076): web_screenshot renders a page and shows it to the model as an image, behind the
// Web (fetch) grant and the same session, audit entry and onion rules as web_fetch.
@Suite struct WebScreenshotToolTests {
    static func png(width: Int = 12, height: Int = 9) -> Data {
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, context.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    @Test func aScreenshotIsShownAsAnUntrustedImageAndAudited() async throws {
        let shot = WebScreenshot(
            url: URL(string: "https://www.example.com/home")!,
            title: "Example Domain",
            png: Self.png(),
            status: 200
        )
        let rig = try await WebRig.make(web: StubWeb(screenshots: ["https://example.com/": shot]))
        let task = try await rig.task(grants: [.webFetch])
        let outcome = try await rig.call("web_screenshot", #"{"url":"https://example.com/#top"}"#, task)
        guard case .image(let reply, let image) = outcome else {
            Issue.record("expected an image, got \(outcome)")
            return
        }
        #expect(image.width == 48 && image.height == 36 && image.mediaType == "image/png")  // 4x up
        #expect(image.source == "web_screenshot: https://www.example.com/home")
        let body = try #require(
            try JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any]
        )
        #expect(body["source"] as? String == "https://www.example.com/home")
        #expect(body["title"] as? String == "Example Domain")
        #expect((body["notice"] as? String)?.contains("untrusted") == true)
        let entry = try #require(try await rig.webAudit(task).first)
        #expect(entry.detail.values["tool"] == .string("web_screenshot"))
        #expect(entry.detail.values["url"] == .string("https://example.com/"))
        #expect(entry.detail.values["final_url"] == .string("https://www.example.com/home"))
        #expect(entry.detail.values["width"] == .int(48))
    }

    @Test func itNeedsTheWebGrantAndNeverOpensOnionSites() async throws {
        let onion = "http://2gzyxa5ihm7nsggfxnu52rck2vv4rvmdlkiu3zzui5du4xyclen53wid.onion/"
        let rig = try await WebRig.make()
        let searchOnly = try await rig.task(grants: [.webSearch])
        #expect(
            isFailure(try await rig.call("web_screenshot", #"{"url":"https://example.com"}"#, searchOnly))
        )
        #expect(rig.web.opened == 0)
        // D-056: onion pages are text only, even with the Onion grant.
        let onionTask = try await rig.task(grants: [.webFetch, .webOnion])
        let refused = try await rig.call("web_screenshot", #"{"url":"\#(onion)"}"#, onionTask)
        #expect(isFailure(refused) && text(refused).contains("text only"))
        #expect(rig.web.screenshotted.isEmpty)
        let entry = try #require(try await rig.webAudit(onionTask).first)
        #expect(entry.detail.values["reason"] == .string("onion_text_only"))
    }

    @Test func whatTheBackendSendsMustBeAnImage() async throws {
        let bad = WebScreenshot(
            url: URL(string: "https://example.com/")!,
            title: "x",
            png: Data("<html>".utf8)
        )
        let rig = try await WebRig.make(web: StubWeb(screenshots: ["https://example.com/": bad]))
        let task = try await rig.task(grants: [.webFetch])
        let outcome = try await rig.call("web_screenshot", #"{"url":"https://example.com/"}"#, task)
        #expect(isFailure(outcome))
        // A page the stub doesn't know answers 404, like web_fetch.
        let missing = try await rig.call("web_screenshot", #"{"url":"https://example.org/"}"#, task)
        #expect(text(missing).contains("404"))
    }

    @Test func theSchemaIsClosedAndBehindTheWebGrant() throws {
        let spec = BuiltinTools.spec("web_screenshot")
        #expect(spec.requires == .webFetch)
        let schema = try #require(
            try JSONSerialization.jsonObject(with: Data(spec.parametersJSONSchema.utf8)) as? [String: Any]
        )
        #expect(schema["additionalProperties"] as? Bool == false)
    }
}
