import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Synchronization
import Testing

// ST-001 (p4-tools): `run_command` and `write_file` over the task's sandbox, on the in-memory
// stub runtime. The real runtime is covered by MinionsContainerTests and `check-sandbox`.

/// Records the commands the stub sandbox was asked to run.
private final class CommandLog: Sendable {
    private let seen = Mutex<[SandboxCommand]>([])
    var commands: [SandboxCommand] { seen.withLock { $0 } }
    func add(_ command: SandboxCommand) { seen.withLock { $0.append(command) } }
}

private struct SandboxRig {
    let stores: EngineStores
    let agent: AgentProfile
    let runtime: StubSandboxRuntime
    let sessions: SandboxSessions
    let log: CommandLog

    static func make(
        unavailable: String? = nil,
        outcome: @escaping @Sendable (SandboxCommand) -> StubCommandOutcome = { _ in
            StubCommandOutcome(stdout: "ran\n")
        },
        beforeDestroy: SandboxSessions.Harvest? = nil
    ) async throws -> SandboxRig {
        let stores = try MinionsStores.inMemory()
        let agent = AgentProfile(
            name: "Scout",
            instructions: "Be brief.",
            allowedCapabilities: [.sandbox, .workspaceRead]
        )
        try await stores.agents.saveAgent(agent)
        let log = CommandLog()
        let runtime = StubSandboxRuntime(unavailableReason: unavailable) { command in
            log.add(command)
            return outcome(command)
        }
        return SandboxRig(
            stores: stores,
            agent: agent,
            runtime: runtime,
            sessions: SandboxSessions(runtime: runtime, beforeDestroy: beforeDestroy),
            log: log
        )
    }

    init(
        stores: EngineStores,
        agent: AgentProfile,
        runtime: StubSandboxRuntime,
        sessions: SandboxSessions,
        log: CommandLog
    ) {
        self.stores = stores
        self.agent = agent
        self.runtime = runtime
        self.sessions = sessions
        self.log = log
    }

    var registry: ToolRegistry { ToolRegistry(SandboxTools.all(sessions: sessions)) }

    func task(grants: Set<Capability> = [.sandbox], workspace: URL? = nil) async throws -> TaskRecord {
        try await stores.lifecycle.create(
            NewTask(agentID: agent.id, request: "do it", grants: grants, workspace: workspace),
            by: .user
        )
    }

    func context(_ task: TaskRecord) -> ToolContext {
        ToolContext(task: task, agent: agent, workspace: task.workspace)
    }

    func call(_ name: String, _ args: String, _ task: TaskRecord) async throws -> ToolOutcome {
        try await registry.run(ToolCall(id: "c", name: name, argumentsJSON: args), context: context(task))
    }

    func file(_ path: String, of task: TaskRecord) async throws -> String? {
        let sandbox = try await sessions.open(taskID: task.id, workspace: nil).sandbox
        guard let data = try? await sandbox.readFile(try SandboxPath(path), maxBytes: nil) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

private func temporaryFolder(_ files: [String: Data]) throws -> URL {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("minions-sandbox-tests-\(UUID().uuidString)", isDirectory: true)
    for (path, data) in files {
        let file = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: file)
    }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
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

@Suite struct WorkspaceSnapshotTests {
    @Test func copiesTextFilesAndLeavesOutTheRest() throws {
        let folder = try temporaryFolder([
            "calc.py": Data("def add(a, b):\n    return a - b\n".utf8),
            "docs/notes.md": Data("Café\n".utf8),
            ".env": Data("SECRET=1\n".utf8),
            ".git/config": Data("[core]\n".utf8),
            "node_modules/x/index.js": Data("x\n".utf8),
            "server.key": Data("key\n".utf8),
            "image.bin": Data([0x89, 0x50, 0x00, 0x01]),
            "latin1.txt": Data([0x63, 0x61, 0x66, 0xE9]),
            "big.txt": Data(repeating: 0x61, count: WorkspaceSnapshot.maxFileBytes + 1),
        ])
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createSymbolicLink(
            atPath: folder.appendingPathComponent("link.txt").path,
            withDestinationPath: "/etc/hosts"
        )

        let snapshot = try #require(WorkspaceSnapshot.read(folder))
        #expect(snapshot.files.map(\.path.description) == ["calc.py", "docs/notes.md"])
        #expect(String(decoding: snapshot.files[1].contents, as: UTF8.self) == "Café\n")
        // Binary, not UTF-8, too large and the symlink are counted; hidden, build and key paths
        // are simply never part of the copy.
        #expect(snapshot.skipped == 4)
        #expect(!snapshot.truncated)
    }

    @Test func stopsAtTheTotalSizeLimitAndSaysSo() throws {
        var files: [String: Data] = [:]
        let each = WorkspaceSnapshot.maxFileBytes
        for index in 0..<(WorkspaceSnapshot.maxTotalBytes / each + 2) {
            files[String(format: "f%02d.txt", index)] = Data(repeating: 0x61, count: each)
        }
        let folder = try temporaryFolder(files)
        defer { try? FileManager.default.removeItem(at: folder) }
        let snapshot = try #require(WorkspaceSnapshot.read(folder))
        #expect(snapshot.truncated)
        #expect(snapshot.totalBytes <= WorkspaceSnapshot.maxTotalBytes)
        #expect(snapshot.files.count == WorkspaceSnapshot.maxTotalBytes / each)
    }

    @Test func aMissingFolderOrAFileIsNoSnapshot() throws {
        let folder = try temporaryFolder(["a.txt": Data("a".utf8)])
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(WorkspaceSnapshot.read(folder.appendingPathComponent("nope")) == nil)
        #expect(WorkspaceSnapshot.read(folder.appendingPathComponent("a.txt")) == nil)
    }
}

@Suite struct SandboxToolsTests {
    @Test func theToolsNeedTheSandboxGrant() async throws {
        let rig = try await SandboxRig.make()
        let without = try await rig.task(grants: [.workspaceRead])
        #expect(rig.registry.specs(for: rig.context(without)).isEmpty)
        let refused = try await rig.call("run_command", #"{"command":"id"}"#, without)
        #expect(refused == .failure("This task has no sandbox grant, so run_command is not available."))
        let written = try await rig.call("write_file", #"{"path":"a.txt","content":"a"}"#, without)
        #expect(isFailure(written))
        // Refused before any handler ran: no sandbox was made and nothing was run.
        #expect(await rig.runtime.liveTaskIDs.isEmpty && rig.log.commands.isEmpty)

        let with = try await rig.task()
        #expect(rig.registry.specs(for: rig.context(with)).map(\.name) == ["run_command", "write_file"])
    }

    @Test func runCommandRunsTheSandboxShellAndReportsTheResult() async throws {
        let rig = try await SandboxRig.make { _ in
            StubCommandOutcome(exitCode: 3, stdout: "Hello, Minions\n", stderr: "warn\n")
        }
        let task = try await rig.task()
        let first = try await rig.call("run_command", #"{"command":"python3 hello.py; echo $HOME"}"#, task)
        #expect(
            first
                == .result(
                    "[A fresh sandbox was started for this task. It is empty: the task has no workspace folder.]\n"
                        + "exit code 3\n--- stdout ---\nHello, Minions\n--- stderr ---\nwarn"
                )
        )
        // The script is one argument of the sandbox's shell: nothing is split or expanded here.
        #expect(rig.log.commands.map(\.argv) == [["/bin/sh", "-c", "python3 hello.py; echo $HOME"]])
        #expect(rig.log.commands[0].timeout == nil && rig.log.commands[0].outputCap == 24 * 1024)

        // The same sandbox serves the next call, so no second notice.
        let second = try await rig.call("run_command", #"{"command":"true","timeout_seconds":5}"#, task)
        #expect(text(second).hasPrefix("exit code 3"))
        #expect(rig.log.commands[1].timeout == .seconds(5))
        #expect(await rig.runtime.liveTaskIDs == [task.id])
    }

    @Test func runCommandRefusesBadArgumentsBeforeMakingASandbox() async throws {
        let rig = try await SandboxRig.make()
        let task = try await rig.task()
        let long = String(repeating: "a", count: 32 * 1024 + 1)
        for args in [
            #"{}"#, #"{"command":""}"#, #"{"command":"   "}"#, #"{"command":["ls"]}"#,
            #"{"command":"ls","argv":["ls"]}"#, #"{"command":"ls","timeout_seconds":0}"#,
            #"{"command":"ls","timeout_seconds":601}"#, #"{"command":"a\u0000b"}"#,
            #"{"command":"\#(long)"}"#,
        ] {
            #expect(isFailure(try await rig.call("run_command", args, task)), "\(args.prefix(60))")
        }
        #expect(await rig.runtime.liveTaskIDs.isEmpty && rig.log.commands.isEmpty)
    }

    @Test func aTimedOutOrSilentCommandIsStillAResult() async throws {
        let rig = try await SandboxRig.make { command in
            command.argv[2] == "sleep 100"
                ? StubCommandOutcome(stdout: "partial\n", duration: .seconds(10)) : StubCommandOutcome()
        }
        let task = try await rig.task()
        let slow = try await rig.call("run_command", #"{"command":"sleep 100","timeout_seconds":2}"#, task)
        #expect(text(slow).contains("timed out after 2 s: the command was stopped and has no exit code"))
        #expect(text(slow).contains("partial") && !isFailure(slow))
        let quiet = try await rig.call("run_command", #"{"command":"true"}"#, task)
        #expect(quiet == .result("exit code 0\n(no output)"))
    }

    @Test func longOutputIsCutAndSaysSo() async throws {
        let rig = try await SandboxRig.make { _ in
            StubCommandOutcome(stdout: String(repeating: "x", count: 30 * 1024))
        }
        let task = try await rig.task()
        let result = text(try await rig.call("run_command", #"{"command":"yes"}"#, task))
        #expect(result.hasSuffix("[stdout cut at 24576 bytes]"))
        #expect(result.utf8.count < AgentLoop.maxToolResultBytes)
    }

    @Test func theWorkspaceIsCopiedInAndTheHostFolderIsNeverChanged() async throws {
        let folder = try temporaryFolder([
            "calc.py": Data("return a - b\n".utf8), "src/util.py": Data("x = 1\n".utf8),
            ".env": Data("SECRET=1\n".utf8), "blob.bin": Data([0, 1, 2]),
        ])
        defer { try? FileManager.default.removeItem(at: folder) }
        let rig = try await SandboxRig.make()
        let task = try await rig.task(workspace: folder)

        let wrote = try await rig.call("write_file", #"{"path":"calc.py","content":"return a + b\n"}"#, task)
        #expect(
            wrote
                == .result(
                    "[A fresh sandbox was started for this task. 2 workspace text files copied in; 1 left out "
                        + "(too large, not text, or a link). Hidden and build paths are never copied.]\n"
                        + "Wrote 13 bytes to calc.py in the sandbox."
                )
        )
        #expect(try await rig.file("calc.py", of: task) == "return a + b\n")
        #expect(try await rig.file("src/util.py", of: task) == "x = 1\n")
        #expect(try await rig.file(".env", of: task) == nil)
        // The sandbox holds a copy: the user's file is as it was.
        #expect(
            try String(contentsOf: folder.appendingPathComponent("calc.py"), encoding: .utf8)
                == "return a - b\n"
        )

        let nested = try await rig.call("write_file", #"{"path":"out/deep/new.txt","content":""}"#, task)
        #expect(nested == .result("Wrote 0 bytes to out/deep/new.txt in the sandbox."))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("out").path))
    }

    @Test func writeFileRefusesPathsThatLeaveTheWorkspaceAndOversizedContent() async throws {
        let rig = try await SandboxRig.make()
        let task = try await rig.task()
        let big = String(repeating: "a", count: 256 * 1024 + 1)
        for args in [
            #"{"path":"/etc/passwd","content":"x"}"#, #"{"path":"../x","content":"x"}"#,
            #"{"path":"a/../../x","content":"x"}"#, #"{"path":"~/x","content":"x"}"#,
            #"{"path":"","content":"x"}"#, #"{"path":".","content":"x"}"#, #"{"path":"a.txt"}"#,
            #"{"path":"a.txt","content":"x","mode":"777"}"#, #"{"path":"a\\b","content":"x"}"#,
            #"{"path":"a.txt","content":"\#(big)"}"#,
        ] {
            #expect(isFailure(try await rig.call("write_file", args, task)), "\(args.prefix(60))")
        }
        #expect(await rig.runtime.liveTaskIDs.isEmpty)
    }

    @Test func anUnavailableRuntimeIsReportedAndNothingRunsAnywhere() async throws {
        let rig = try await SandboxRig.make(unavailable: "the container service isn't running.")
        let task = try await rig.task()
        let outcome = try await rig.call("run_command", #"{"command":"id"}"#, task)
        #expect(isFailure(outcome))
        #expect(text(outcome).contains("the container service isn't running."))
        #expect(text(outcome).contains("Nothing was run") && text(outcome).contains("do not retry"))
        #expect(rig.log.commands.isEmpty)
        #expect(await rig.sessions.openTaskIDs.isEmpty)
    }

    @Test func eachTaskHasItsOwnSandbox() async throws {
        let rig = try await SandboxRig.make()
        let (one, two) = (try await rig.task(), try await rig.task())
        _ = try await rig.call("write_file", #"{"path":"mine.txt","content":"one"}"#, one)
        _ = try await rig.call("run_command", #"{"command":"ls"}"#, two)
        #expect(try await rig.file("mine.txt", of: one) == "one")
        #expect(try await rig.file("mine.txt", of: two) == nil)
        await rig.sessions.close(taskID: one.id)
        #expect(await rig.runtime.liveTaskIDs == [two.id])
        await rig.sessions.closeAll()
        #expect(await rig.runtime.liveTaskIDs.isEmpty)
    }
}

@Suite struct SandboxInTheLoopTests {
    private func loop(_ rig: SandboxRig, _ model: LoopScriptModel, extra: [any ToolHandler] = []) -> AgentLoop
    {
        AgentLoop(
            stores: rig.stores,
            model: model,
            tools: ToolRegistry(SandboxTools.all(sessions: rig.sessions) + extra),
            sandboxes: rig.sessions
        )
    }

    @Test func aFinishedTaskGivesItsSandboxUpAfterTheHarvest() async throws {
        let harvested = Mutex<[String]>([])
        let rig = try await SandboxRig.make(
            outcome: { _ in StubCommandOutcome(stdout: "Hello, Minions\n") },
            beforeDestroy: { _, sandbox in
                let files = (try? await sandbox.listFiles().files.map(\.description)) ?? []
                harvested.withLock { $0 = files }
            }
        )
        let model = LoopScriptModel([
            callTurn(
                "write_file",
                args: #"{"path":"hello.py","content":"print('Hello, Minions')"}"#,
                id: "w"
            ),
            callTurn("run_command", args: #"{"command":"python3 hello.py"}"#, id: "r"),
            answerTurn("It prints Hello, Minions."),
        ])
        let task = try await rig.task()
        let done = try await loop(rig, model).run(taskID: task.id)

        #expect(done.state == .completed)
        #expect(harvested.withLock { $0 } == ["hello.py"])
        #expect(await rig.runtime.liveTaskIDs.isEmpty)
        let steps = try #require(try await rig.stores.tasks.detail(id: task.id)).steps
        let results = steps.filter { $0.kind == .toolResult }.map(\.content)
        #expect(results.count == 2 && results[0].contains("Wrote 23 bytes to hello.py"))
        #expect(results[1] == "exit code 0\n--- stdout ---\nHello, Minions")
        // The model was offered exactly the sandbox tools its grant allows, and told where its
        // files are.
        #expect(model.requests[0].tools.map(\.name) == ["run_command", "write_file"])
        #expect(model.requests[0].messages[0].content.contains("offline Linux sandbox"))
        // The audit trail names the tool, never the command or the file.
        let audit = try await rig.stores.audit.entries(matching: AuditFilter(), before: nil, limit: 100)
            .filter { $0.action == .toolCall }
        #expect(audit.count == 2)
    }

    @Test func aTaskWithoutTheGrantIsNotToldAboutASandbox() async throws {
        let rig = try await SandboxRig.make()
        let model = LoopScriptModel([answerTurn("hi")])
        let task = try await rig.task(grants: [.workspaceRead])
        _ = try await loop(rig, model).run(taskID: task.id)
        #expect(model.requests[0].tools.isEmpty)
        #expect(!model.requests[0].messages[0].content.contains("sandbox"))
    }

    @Test func aFailedTaskGivesItsSandboxUpToo() async throws {
        let rig = try await SandboxRig.make()
        let model = LoopScriptModel([callTurn("run_command", args: #"{"command":"ls"}"#), .fail])
        let task = try await rig.task()
        let done = try await loop(rig, model).run(taskID: task.id)
        #expect(done.state == .failed)
        #expect(await rig.runtime.liveTaskIDs.isEmpty)
    }

    @Test func aWaitingTaskKeepsItsSandboxUntilItIsCancelledOrTheQueueStops() async throws {
        let rig = try await SandboxRig.make()
        let ask = FakeTool("ask_user", outcome: .askUser(question: "q?"))
        func script() -> LoopScriptModel {
            LoopScriptModel([
                callTurn("write_file", args: #"{"path":"draft.txt","content":"v1"}"#, id: "w"),
                callTurn("ask_user", id: "q"),
                callTurn("run_command", args: #"{"command":"cat draft.txt"}"#, id: "r"),
                answerTurn("done"),
            ])
        }

        // Answered: the run after the answer finds the same sandbox, then the task ends it.
        let answeredLoop = loop(rig, script(), extra: [ask])
        let answered = try await rig.task()
        #expect(try await answeredLoop.run(taskID: answered.id).state == .waiting)
        #expect(await rig.runtime.liveTaskIDs == [answered.id])
        try await answeredLoop.answer(taskID: answered.id, text: "go on")
        #expect(try await answeredLoop.run(taskID: answered.id).state == .completed)
        let results = try #require(try await rig.stores.tasks.detail(id: answered.id)).steps
            .filter { $0.kind == .toolResult && $0.toolName == "run_command" }.map(\.content)
        // No "fresh sandbox" notice: it is the one the file was written in.
        #expect(results == ["exit code 0\n--- stdout ---\nran"])
        #expect(await rig.runtime.liveTaskIDs.isEmpty)

        // Cancelled while waiting.
        let queue = TaskQueue(loop: loop(rig, script(), extra: [ask]))
        let cancelled = try await rig.task()
        await queue.start()
        #expect(try await eventually { try await rig.stores.tasks.task(id: cancelled.id)?.state == .waiting })
        #expect(await rig.runtime.liveTaskIDs == [cancelled.id])
        try await queue.cancel(taskID: cancelled.id)
        #expect(await rig.runtime.liveTaskIDs.isEmpty)
        await queue.stop()

        // Still waiting when the queue stops (quit).
        let stopping = TaskQueue(loop: loop(rig, script(), extra: [ask]))
        let left = try await rig.task()
        await stopping.start()
        #expect(try await eventually { try await rig.stores.tasks.task(id: left.id)?.state == .waiting })
        await stopping.stop()
        #expect(await rig.runtime.liveTaskIDs.isEmpty)
        #expect(try await rig.stores.tasks.task(id: left.id)?.state == .waiting)
    }

    // Seen live many times: a small model wraps a path or a whole command in one extra pair of
    // quotes. Run verbatim, the path becomes a file named `"calc.py"` and the command exits 127.
    @Test func onePairOfQuotesAroundAPathOrAWholeCommandIsTakenOff() async throws {
        let rig = try await SandboxRig.make()
        let task = try await rig.task()
        let wrote = try await rig.call("write_file", #"{"path":"\"src/calc.py\"","content":"x"}"#, task)
        #expect(text(wrote).contains("to src/calc.py in the sandbox"))
        #expect(try await rig.file("src/calc.py", of: task) == "x")
        _ = try await rig.call("write_file", #"{"path":"'b.py'","content":"y"}"#, task)
        #expect(try await rig.file("b.py", of: task) == "y")

        let ran = try await rig.call("run_command", #"{"command":"\"python3 test_calc.py\""}"#, task)
        #expect(rig.log.commands.last?.argv == ["/bin/sh", "-c", "python3 test_calc.py"])
        #expect(text(ran).hasPrefix("[The command arrived wrapped in quotes; it was run without them.]\n"))

        // Quotes that mean something to the shell are left alone.
        for command in [#""my prog" --flag"#, #""a" "b""#, #"echo "hi""#, #"'it' 's'"#, #"""#, #""x"#] {
            let json = String(decoding: try JSONEncoder().encode(["command": command]), as: UTF8.self)
            let outcome = try await rig.call("run_command", json, task)
            #expect(rig.log.commands.last?.argv == ["/bin/sh", "-c", command], "\(command)")
            #expect(!text(outcome).contains("wrapped in quotes"))
        }
    }

    @Test func theEngineOffersSandboxToolsOnItsBackendsRuntime() async throws {
        let backend = StubBackend()
        let stores = try MinionsStores.inMemory()
        let engine = MinionsEngine(backend: backend, stores: stores)
        let sessions = engine.makeSandboxSessions()
        let names = engine.allTools(
            coordinator: TaskCoordinator(),
            sandboxes: sessions,
            web: engine.makeWebSessions()
        ).map(\.spec.name)
        #expect(names.contains("run_command") && names.contains("write_file"))
        #expect(Set(names).isSubset(of: Set(BuiltinTools.all.map(\.name))))
        #expect(sessions.runtime.runtimeName == "stub")
    }
}

@Suite struct SandboxBenchTests {
    /// Plays `write_run_python`: writes the file, runs it, answers.
    private final class Coder: ChatModel {
        let modelName = "coder"
        func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
            let prompt = request.messages.first { $0.role == .user }?.content ?? ""
            let results = request.messages.filter { $0.role == .tool }.count
            var events: [GenerationEvent]
            if prompt.hasPrefix("Reply with OK") {
                events = [.text("OK")]
            } else if results == 0 {
                events = [
                    .toolCall(
                        ToolCall(
                            id: "",
                            name: "write_file",
                            argumentsJSON: #"{"path":"hello.py","content":"print('Hello, Minions')\n"}"#
                        )
                    )
                ]
            } else if results == 1 {
                events = [
                    .toolCall(
                        ToolCall(
                            id: "",
                            name: "run_command",
                            argumentsJSON: #"{"command":"python3 hello.py"}"#
                        )
                    )
                ]
            } else {
                events = [.text("Done.")]
            }
            events.append(
                .finished(GenerationStats(promptTokens: 10, completionTokens: 20, decodeSeconds: 0.2))
            )
            return AsyncThrowingStream { continuation in
                for event in events { continuation.yield(event) }
                continuation.finish()
            }
        }
    }

    @Test func sandboxCasesRunWhenTheRunnerHasASandboxAndAreSkippedWithout() async throws {
        let runtime = StubSandboxRuntime { command in
            StubCommandOutcome(stdout: command.argv[2].contains("hello.py") ? "Hello, Minions\n" : "")
        }
        let runner = BenchRunner(
            configs: [BenchConfig(label: "A", model: Coder())],
            suite: "write_run_python",
            repeats: 1,
            stores: { try MinionsStores.inMemory() },
            sandbox: runtime
        )
        let fix = try #require(BenchCase.named("fix_bug"))
        #expect(runner.blocker(for: fix) == nil)
        let report = try await runner.run()
        let run = try #require(report.runs.first)
        // The check read hello.py back out of the sandbox and saw the command's output.
        #expect(run.pass && run.error == nil && run.toolCalls == 2)
        #expect(report.skipped.isEmpty)
        #expect(await runtime.liveTaskIDs.isEmpty)

        var without = runner
        without.sandbox = nil
        #expect(without.blocker(for: fix) == "sandbox")
        var noStores = runner
        noStores.stores = nil
        #expect(noStores.blocker(for: fix) == "sandbox")
    }

    @Test func aSandboxCasesFilesAreCopiedIntoItsSandbox() async throws {
        let seen = Mutex<[String: String]>([:])
        let runtime = StubSandboxRuntime()
        let sessions = SandboxSessions(runtime: runtime) { _, sandbox in
            let files = await SandboxSessions.textFiles(in: sandbox)
            seen.withLock { $0 = files }
        }
        let fix = try #require(BenchCase.named("fix_bug"))
        let folder = try temporaryFolder(fix.files.mapValues { Data($0.utf8) })
        defer { try? FileManager.default.removeItem(at: folder) }
        let id = UUID()
        _ = try await sessions.open(taskID: id, workspace: folder)
        await sessions.close(taskID: id)
        #expect(seen.withLock { $0 } == fix.files)
    }
}
