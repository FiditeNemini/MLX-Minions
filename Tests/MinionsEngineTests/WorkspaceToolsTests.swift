import CoreGraphics
import Darwin
import Foundation
import ImageIO
import MinionsCore
import MinionsEngine
import Testing

/// A fresh temp folder holding `ws/` (the workspace) and `outside/` (what must stay unreachable).
private struct Sandbox {
    let base: URL
    let ws: URL
    let outside: URL

    init() throws {
        let fm = FileManager.default
        base = fm.temporaryDirectory.appendingPathComponent("ws-tests-\(UUID().uuidString)")
        ws = base.appendingPathComponent("ws")
        outside = base.appendingPathComponent("outside")
        try fm.createDirectory(at: ws, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
    }

    func write(_ text: String, _ relative: String, in root: URL? = nil) throws {
        let url = (root ?? ws).appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: url)
    }

    func link(_ name: String, to target: URL, in root: URL? = nil) throws {
        try FileManager.default.createSymbolicLink(
            at: (root ?? ws).appendingPathComponent(name),
            withDestinationURL: target
        )
    }

    func cleanup() { try? FileManager.default.removeItem(at: base) }

    var tools: [String: any ToolHandler] {
        Dictionary(uniqueKeysWithValues: WorkspaceTools.all.map { ($0.spec.name, $0) })
    }

    func context(
        workspace: URL?,
        grants: Set<Capability> = [.workspaceRead],
        allowed: Set<Capability> = [.workspaceRead]
    ) -> ToolContext {
        let agent = AgentProfile(name: "a", instructions: "", allowedCapabilities: allowed)
        let now = Date()
        let task = TaskRecord(
            id: UUID(),
            agentID: agent.id,
            request: "r",
            grants: grants,
            createdAt: now,
            updatedAt: now
        )
        return ToolContext(task: task, agent: agent, workspace: workspace)
    }

    func call(_ tool: String, _ json: String) async throws -> ToolOutcome {
        try await tools[tool]!.call(argumentsJSON: json, context: context(workspace: ws))
    }
}

private func text(_ outcome: ToolOutcome) -> String {
    switch outcome {
    case .result(let s), .failure(let s): s
    case .askUser(let q): q
    case .image(let t, _): t
    }
}

private func isFailure(_ outcome: ToolOutcome) -> Bool {
    if case .failure = outcome { return true }
    return false
}

@Suite struct WorkspaceToolsTests {
    @Test func onePairOfQuotesAroundAPathIsTakenOff() async throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        try box.write("the plan\n", "notes/plan.txt")
        let read = try await box.call("read_file", #"{"path":"\"notes/plan.txt\""}"#)
        #expect(!isFailure(read) && text(read).contains("the plan"))
        let listed = try await box.call("list_files", #"{"path":"'notes'"}"#)
        #expect(!isFailure(listed) && text(listed).contains("plan.txt"))
        // Only a whole wrapped value: a quote inside a name is part of the name.
        #expect(isFailure(try await box.call("read_file", #"{"path":"\"notes\"/plan.txt"}"#)))
    }

    // MARK: list_files

    @Test func listsRootSortedWithFolderMarkers() async throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.write("x", "b.txt")
        try s.write("x", "a.txt")
        try s.write("x", "sub/c.txt")
        try s.write("x", ".env")
        try s.write("x", "node_modules/m.js")
        try s.write("x", "server.pem")
        #expect(try await s.call("list_files", "{}") == .result("a.txt\nb.txt\nsub/"))
        #expect(try await s.call("list_files", #"{"path":"sub"}"#) == .result("c.txt"))
        #expect(try await s.call("list_files", #"{"path":"."}"#) == .result("a.txt\nb.txt\nsub/"))
    }

    @Test func listCapsEntries() async throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        for i in 0..<510 { try s.write("", String(format: "f%04d", i)) }
        let out = text(try await s.call("list_files", "{}"))
        let lines = out.split(separator: "\n")
        #expect(lines.count == 501)
        #expect(lines.last == "… 10 more")
    }

    @Test func listOfAFileIsRefused() async throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.write("x", "a.txt")
        #expect(isFailure(try await s.call("list_files", #"{"path":"a.txt"}"#)))
    }

    // MARK: read_file

    @Test func readsAFile() async throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.write("héllo\nworld\n", "dir/a.txt")
        #expect(try await s.call("read_file", #"{"path":"dir/a.txt"}"#) == .result("héllo\nworld\n"))
        #expect(isFailure(try await s.call("read_file", #"{"path":"missing.txt"}"#)))
        #expect(isFailure(try await s.call("read_file", #"{"path":"dir"}"#)))
    }

    @Test func offsetAndLimitPageThroughAFile() async throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.write("0123456789", "n.txt")
        let first = text(try await s.call("read_file", #"{"path":"n.txt","limit":4}"#))
        #expect(first.hasPrefix("0123\n[truncated: showed bytes 0-4 of 10."))
        #expect(first.contains("offset=4"))
        #expect(try await s.call("read_file", #"{"path":"n.txt","offset":4,"limit":4}"#).isTruncated)
        #expect(try await s.call("read_file", #"{"path":"n.txt","offset":8}"#) == .result("89"))
        #expect(isFailure(try await s.call("read_file", #"{"path":"n.txt","offset":10}"#)))
        #expect(isFailure(try await s.call("read_file", #"{"path":"n.txt","offset":-1}"#)))
        #expect(isFailure(try await s.call("read_file", #"{"path":"n.txt","limit":0}"#)))
    }

    @Test func slicesSplittingACharacterStayValid() async throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.write("aéb", "u.txt")  // bytes: a, c3 a9, b
        let first = text(try await s.call("read_file", #"{"path":"u.txt","limit":2}"#))
        #expect(first.hasPrefix("a\n[truncated: showed bytes 0-1 of 4. Call read_file again with offset=1"))
        #expect(try await s.call("read_file", #"{"path":"u.txt","offset":1}"#) == .result("éb"))
        #expect(try await s.call("read_file", #"{"path":"u.txt","offset":2}"#) == .result("b"))
    }

    @Test func largeFileIsCappedPerCall() async throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.write(String(repeating: "a", count: 300 * 1024), "big.txt")
        let out = text(try await s.call("read_file", #"{"path":"big.txt"}"#))
        #expect(out.contains("[truncated: showed bytes 0-262144 of 307200."))
        #expect(out.contains("offset=262144"))
        #expect(out.utf8.count < 262_144 + 200)
    }

    @Test func binaryFileIsRefused() async throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try Data([0x50, 0x4B, 0x00, 0x01, 0x02]).write(to: s.ws.appendingPathComponent("a.bin"))
        try Data([0xFF, 0xFE, 0x41, 0x42]).write(to: s.ws.appendingPathComponent("b.bin"))
        let nul = try await s.call("read_file", #"{"path":"a.bin"}"#)
        #expect(isFailure(nul))
        #expect(text(nul).contains("not a UTF-8 text file"))
        #expect(isFailure(try await s.call("read_file", #"{"path":"b.bin"}"#)))
    }

    @Test func fifoIsNotReadAndDoesNotHang() async throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        let fifo = s.ws.appendingPathComponent("pipe").path
        #expect(mkfifo(fifo, 0o600) == 0)
        let out = try await s.call("read_file", #"{"path":"pipe"}"#)
        #expect(isFailure(out))
        #expect(isFailure(try await s.call("search_files", #"{"query":"x","path":"pipe"}"#)))
        // Walking over a FIFO skips it too.
        try s.write("needle", "a.txt")
        #expect(text(try await s.call("search_files", #"{"query":"needle"}"#)) == "a.txt:1: needle")
    }

    // MARK: search_files

    @Test func searchFindsCaseInsensitiveLiteralMatches() async throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.write("one\nHello World\nthree a.b\n", "a.txt")
        try s.write("say hello\n", "sub/b.txt")
        try s.write("hello", ".git/config")
        try s.write("hello", "node_modules/x.js")
        try s.write("hello", ".build/y.txt")
        try s.write("hello", "build/z.txt")
        try Data([0x68, 0x65, 0x6C, 0x6C, 0x6F, 0x00]).write(to: s.ws.appendingPathComponent("bin.dat"))
        #expect(
            try await s.call("search_files", #"{"query":"HELLO"}"#)
                == .result("a.txt:2: Hello World\nsub/b.txt:1: say hello")
        )
        #expect(
            try await s.call("search_files", #"{"query":"hello","path":"sub"}"#)
                == .result("sub/b.txt:1: say hello")
        )
        // Literal, not a regex.
        #expect(try await s.call("search_files", #"{"query":"a.b"}"#) == .result("a.txt:3: three a.b"))
        #expect(try await s.call("search_files", #"{"query":"a*b"}"#) == .result("No matches in 3 files."))
        #expect(isFailure(try await s.call("search_files", #"{"query":""}"#)))
    }

    @Test func searchCapsMatchesAndFiles() async throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.write(String(repeating: "hit\n", count: 300), "many.txt")
        let out = text(try await s.call("search_files", #"{"query":"hit"}"#))
        #expect(out.split(separator: "\n").count == 201)
        #expect(out.hasSuffix("[stopped after 200 matches]"))

        let s2 = try Sandbox()
        defer { s2.cleanup() }
        for i in 0..<2010 { try s2.write(i == 1500 ? "hit" : "-", String(format: "f%04d.txt", i)) }
        let out2 = text(try await s2.call("search_files", #"{"query":"hit"}"#))
        #expect(out2 == "f1500.txt:1: hit\n[stopped after scanning 2000 files; narrow the path]")
    }

    @Test func searchTrimsLongLinesAndIgnoresPastTheFileCap() async throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.write("needle " + String(repeating: "z", count: 500), "long.txt")
        let line = text(try await s.call("search_files", #"{"query":"needle"}"#))
        #expect(line.count < 230 && line.hasSuffix("…"))
        // A match beyond the per-file read cap is not seen.
        try s.write(String(repeating: "a", count: 1024 * 1024 + 10) + "\nfarneedle", "huge.txt")
        #expect(text(try await s.call("search_files", #"{"query":"farneedle"}"#)).hasPrefix("No matches"))
    }

    // MARK: confinement

    @Test func hostileLexicalPathsAreRefused() async throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.write("secret", "ok.txt")
        let bad = [
            "", "..", "../outside/x", "sub/../../outside", "a/..", "/etc/passwd", s.outside.path, "~", "~/x",
            "a\\u0000b", ".env", "x/.git/config",
        ]
        for path in bad {
            for json in [
                #"{"path":"\#(path)"}"#
            ] {
                #expect(isFailure(try await s.call("read_file", json)), "read_file \(path)")
                #expect(isFailure(try await s.call("list_files", json)), "list_files \(path)")
                let search = #"{"query":"x","path":"\#(path)"}"#
                #expect(isFailure(try await s.call("search_files", search)), "search_files \(path)")
            }
        }
    }

    @Test func symlinkToFileOutsideIsRefused() async throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.write("TOPSECRET", "x.txt", in: s.outside)
        try s.link("leak", to: s.outside.appendingPathComponent("x.txt"))
        let out = try await s.call("read_file", #"{"path":"leak"}"#)
        #expect(isFailure(out))
        #expect(!text(out).contains("TOPSECRET"))
        #expect(isFailure(try await s.call("search_files", #"{"query":"TOPSECRET","path":"leak"}"#)))
        let found = text(try await s.call("search_files", #"{"query":"TOPSECRET"}"#))
        #expect(!found.contains("TOPSECRET") && !found.contains("leak"))
    }

    @Test func symlinkToDirectoryOutsideIsRefused() async throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.write("TOPSECRET", "x.txt", in: s.outside)
        try s.link("door", to: s.outside)
        #expect(isFailure(try await s.call("list_files", #"{"path":"door"}"#)))
        #expect(isFailure(try await s.call("read_file", #"{"path":"door/x.txt"}"#)))
        #expect(isFailure(try await s.call("search_files", #"{"query":"TOPSECRET","path":"door"}"#)))
        #expect(!text(try await s.call("search_files", #"{"query":"TOPSECRET"}"#)).contains("TOPSECRET"))
        // The link is listed, marked, but never followed.
        #expect(try await s.call("list_files", "{}") == .result("door [symlink]"))
    }

    @Test func symlinkInsideTheWorkspaceStillWorks() async throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.write("inside", "real/a.txt")
        try s.link("alias", to: s.ws.appendingPathComponent("real"))
        #expect(try await s.call("read_file", #"{"path":"alias/a.txt"}"#) == .result("inside"))
        // Walking does not recurse through the directory link, so the file is found once.
        #expect(try await s.call("search_files", #"{"query":"inside"}"#) == .result("real/a.txt:1: inside"))
    }

    @Test func symlinkedWorkspaceRootStillWorks() async throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.write("hello", "a.txt")
        let alias = s.base.appendingPathComponent("alias-root")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: s.ws)
        let ctx = s.context(workspace: alias)
        let read = try await s.tools["read_file"]!.call(argumentsJSON: #"{"path":"a.txt"}"#, context: ctx)
        #expect(read == .result("hello"))
        let list = try await s.tools["list_files"]!.call(argumentsJSON: "{}", context: ctx)
        #expect(list == .result("a.txt"))
        let found = try await s.tools["search_files"]!.call(argumentsJSON: #"{"query":"hell"}"#, context: ctx)
        #expect(found == .result("a.txt:1: hello"))
    }

    @Test func siblingWithSharedPrefixIsNotInsideTheRoot() async throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        let evil = s.base.appendingPathComponent("ws-evil")
        try FileManager.default.createDirectory(at: evil, withIntermediateDirectories: true)
        try s.write("EVIL", "x.txt", in: evil)
        try s.link("sib", to: evil)
        #expect(isFailure(try await s.call("read_file", #"{"path":"sib/x.txt"}"#)))
        #expect(isFailure(try await s.call("list_files", #"{"path":"sib"}"#)))
    }

    // MARK: arguments and context

    @Test func noWorkspaceIsAFailure() async throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        let ctx = s.context(workspace: nil)
        for (name, json) in [
            ("list_files", "{}"), ("read_file", #"{"path":"a"}"#), ("search_files", #"{"query":"a"}"#),
        ] {
            let out = try await s.tools[name]!.call(argumentsJSON: json, context: ctx)
            #expect(out == .failure("This task has no workspace folder."))
        }
    }

    @Test func malformedArgumentsAreFailuresNotThrows() async throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        let cases: [(String, String)] = [
            ("read_file", "not json"), ("read_file", "[]"), ("read_file", "{}"),
            ("read_file", #"{"path":5}"#), ("read_file", #"{"path":"a","offset":"1"}"#),
            ("read_file", #"{"path":"a","offset":1.5}"#), ("read_file", #"{"path":"a","extra":1}"#),
            ("list_files", #"{"path":null,"x":1}"#), ("list_files", #"{"path":[1]}"#),
            ("search_files", "{}"), ("search_files", #"{"query":3}"#),
            ("search_files", #"{"query":"a","w":1}"#),
        ]
        for (name, json) in cases {
            #expect(isFailure(try await s.call(name, json)), "\(name) \(json)")
        }
    }

    @Test func resultsNeverContainTheHostPath() async throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.write("needle", "a.txt")
        try s.link("door", to: s.outside)
        let real = try #require(realpath(s.base.path, nil))
        defer { free(real) }
        let realBase = String(cString: real)
        let calls: [(String, String)] = [
            ("list_files", "{}"), ("list_files", #"{"path":"door"}"#), ("list_files", #"{"path":"nope"}"#),
            ("read_file", #"{"path":"a.txt"}"#), ("read_file", #"{"path":"nope"}"#),
            ("read_file", #"{"path":"\#(s.outside.path)"}"#), ("read_file", #"{"path":"door/x"}"#),
            ("search_files", #"{"query":"needle"}"#), ("search_files", #"{"query":"x","path":"nope"}"#),
        ]
        for (name, json) in calls {
            let out = text(try await s.call(name, json))
            #expect(!out.contains(s.base.path) && !out.contains(realBase), "\(name) \(json): \(out)")
            #expect(!out.contains("ws-tests-"))
        }
    }

    @Test func registryOffersAndRunsTheToolsOnlyWithTheGrant() async throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.write("hello", "a.txt")
        let registry = ToolRegistry(WorkspaceTools.all)
        let denied = s.context(workspace: s.ws, grants: [], allowed: [.workspaceRead])
        let allowedByAgentOnly = s.context(workspace: s.ws, grants: [.workspaceRead], allowed: [])
        let granted = s.context(workspace: s.ws)
        #expect(registry.names == ["list_files", "read_file", "search_files", "view_image"])
        #expect(registry.specs(for: denied).isEmpty)
        #expect(registry.specs(for: allowedByAgentOnly).isEmpty)
        #expect(
            registry.specs(for: granted).map(\.name) == [
                "list_files", "read_file", "search_files", "view_image",
            ]
        )
        let call = ToolCall(id: "1", name: "read_file", argumentsJSON: #"{"path":"a.txt"}"#)
        for ctx in [denied, allowedByAgentOnly] {
            let out = try await registry.run(call, context: ctx)
            #expect(
                out
                    == .failure(
                        ToolRefusal.notGranted(tool: "read_file", capability: .workspaceRead).messageForModel
                    )
            )
        }
        #expect(try await registry.run(call, context: granted) == .result("hello"))
    }

    @Test func builtinSchemasMatchTheHandlers() {
        let builtin = Dictionary(uniqueKeysWithValues: BuiltinTools.all.map { ($0.name, $0) })
        for tool in WorkspaceTools.all {
            #expect(builtin[tool.spec.name] == tool.spec)
            #expect(tool.spec.requires == .workspaceRead)
        }
        #expect(
            BuiltinTools.all.map(\.name) == [
                "list_files", "read_file", "propose_write", "propose_edit", "search_files", "view_image",
                "run_command", "write_file",
                "web_search",
                "web_fetch", "web_screenshot",
                "ask_user", "propose_toolset", "save_artifact", "list_artifacts", "read_artifact",
                "list_agents",
                "send_message", "read_messages", "delegate_task", "wait_for_task",
                "read_improvement_memory", "search_task_history", "read_task_history", "read_feedback",
                "search_help", "propose_improvement",
            ]
        )
    }
}

extension ToolOutcome {
    fileprivate var isTruncated: Bool {
        if case .result(let s) = self { return s.contains("[truncated:") }
        return false
    }
}

// rt-006 (D-076): view_image opens an image in the workspace, sanitised; nothing else.
@Suite struct ViewImageToolTests {
    @Test func anImageInTheWorkspaceIsShownAndOthersAreRefused() async throws {
        let box = try Sandbox()
        let context = CGContext(
            data: nil,
            width: 8,
            height: 6,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        let png = NSMutableData()
        let dest = CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, context.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        try (png as Data).write(to: box.ws.appendingPathComponent("chart.png"))
        try box.write("not an image", "notes.txt")
        try box.write("secret", "s.png", in: box.outside)

        let shown = try await box.call("view_image", #"{"path":"chart.png"}"#)
        guard case .image(let text, let image) = shown else {
            Issue.record("expected an image, got \(shown)")
            return
        }
        #expect(text.contains("chart.png") && image.width == 32 && image.height == 24)
        #expect(image.source == "view_image: chart.png")
        let notImage = try await box.call("view_image", #"{"path":"notes.txt"}"#)
        #expect({ if case .failure = notImage { true } else { false } }())
        let escape = try await box.call("view_image", #"{"path":"../outside/s.png"}"#)
        #expect({ if case .failure = escape { true } else { false } }())
    }

    /// A PDF of `pages` pages, each `width`×`height` points, filled grey.
    static func pdf(pages: Int, width: CGFloat = 200, height: CGFloat = 100) -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: width, height: height)
        let context = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil)!
        for _ in 0..<pages {
            context.beginPDFPage(nil)
            context.setFillColor(gray: 0.5, alpha: 1)
            context.fill(CGRect(x: 10, y: 10, width: 50, height: 30))
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    // rt-006 (D-076): PDF pages as images. view_image renders the page asked for (default 1),
    // sanitised and size-capped like any image; a page that isn't there is refused.
    @Test func aPDFPageIsRenderedAndPagesOutOfRangeAreRefused() async throws {
        let box = try Sandbox()
        try Self.pdf(pages: 2).write(to: box.ws.appendingPathComponent("report.pdf"))
        let first = try await box.call("view_image", #"{"path":"report.pdf"}"#)
        guard case .image(let text, let image) = first else {
            Issue.record("expected an image, got \(first)")
            return
        }
        #expect(text.contains("page 1 of 2"))
        #expect(image.source == "view_image: report.pdf page 1")
        // A small page is drawn large enough to read (about 1 MP), keeping its shape.
        #expect(abs(image.width - 2 * image.height) <= 1)
        #expect(image.width * image.height >= ImageIntake.minPixels)
        #expect(image.width * image.height <= ImageIntake.maxPixels)
        let second = try await box.call("view_image", #"{"path":"report.pdf","page":2}"#)
        guard case .image(let text2, _) = second else {
            Issue.record("expected page 2, got \(second)")
            return
        }
        #expect(text2.contains("page 2 of 2"))
        let beyond = try await box.call("view_image", #"{"path":"report.pdf","page":3}"#)
        guard case .failure(let why) = beyond else {
            Issue.record("expected a refusal, got \(beyond)")
            return
        }
        #expect(why.contains("2 pages"))
        #expect(
            { if case .failure = $0 { true } else { false } }(
                try await box.call("view_image", #"{"path":"report.pdf","page":0}"#)
            )
        )
    }

    @Test func aHugePDFPageStaysUnderThePixelBudget() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let page = try ImageIntake.intakePDF(
            Self.pdf(pages: 1, width: 5000, height: 3000),
            page: 1,
            source: "big",
            into: folder
        )
        #expect(page.image.width * page.image.height <= ImageIntake.maxPixels)
        #expect(page.pageCount == 1)
        #expect(throws: ImageIntake.Problem.self) {
            try ImageIntake.intakePDF(Data("not a pdf".utf8), page: 1, source: "x", into: folder)
        }
    }
}
