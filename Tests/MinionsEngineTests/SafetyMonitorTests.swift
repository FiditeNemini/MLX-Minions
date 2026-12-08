import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Testing

// Safety monitor (D-065): Pause All Agents, risk flags, the full-detail timeline, search and the
// training export.

@Suite struct PauseGateTests {
    @Test func waitsUntilResumedAndReturnsAtOnceWhenRunning() async throws {
        let gate = PauseGate()
        try await gate.waitWhilePaused()  // not paused: no wait
        #expect(gate.pause())
        #expect(!gate.pause())
        let waiter = Task { try await gate.waitWhilePaused() }
        #expect(try await eventually { gate.heldCount == 1 })
        #expect(gate.resume())
        try await waiter.value
        #expect(!gate.resume())
        #expect(gate.heldCount == 0)
    }

    @Test func cancellingAHeldTaskEndsItsWait() async throws {
        let gate = PauseGate()
        gate.pause()
        let waiter = Task { try await gate.waitWhilePaused() }
        #expect(try await eventually { gate.heldCount == 1 })
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        #expect(gate.heldCount == 0)
        #expect(gate.isPaused)
    }
}

@Suite struct PauseAllAgentsTests {
    @Test func aPausedTaskFinishesItsTurnButHoldsItsToolCallsUntilResume() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task(grants: [.workspaceRead])
        let tool = FakeTool("read_file", requires: .workspaceRead)
        let gate = PauseGate()
        gate.pause()
        let model = LoopScriptModel([callTurn("read_file"), answerTurn("done")])
        let loop = AgentLoop(stores: rig.stores, model: model, tools: ToolRegistry([tool]), pause: gate)
        let run = Task { try await loop.run(taskID: task.id) }

        #expect(try await eventually { gate.heldCount == 1 })
        #expect(tool.calls == 0)
        let held = try #require(try await rig.stores.tasks.detail(id: task.id))
        #expect(held.steps.map(\.kind) == [.modelTurn, .event])
        #expect(held.steps.last?.content.contains("paused") == true)
        #expect(held.task.state == .running)

        gate.resume()
        let done = try await run.value
        #expect(done.state == .completed)
        #expect(tool.calls == 1)
    }

    @Test func cancellingAHeldTaskCancelsIt() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task(grants: [.workspaceRead])
        let gate = PauseGate()
        gate.pause()
        let loop = AgentLoop(
            stores: rig.stores,
            model: LoopScriptModel([callTurn("read_file")]),
            tools: ToolRegistry([FakeTool("read_file", requires: .workspaceRead)]),
            pause: gate
        )
        let run = Task { try await loop.run(taskID: task.id) }
        #expect(try await eventually { gate.heldCount == 1 })
        run.cancel()
        #expect(try await run.value.state == .cancelled)
    }

    @Test func theQueueStartsNothingWhilePausedAndAuditsBothSwitches() async throws {
        let rig = try await Rig.make()
        let queue = TaskQueue(
            loop: AgentLoop(
                stores: rig.stores,
                model: LoopScriptModel([answerTurn("hi")]),
                tools: ToolRegistry([])
            ),
            maxConcurrent: 2
        )
        #expect(try await queue.pauseAll())
        #expect(try await !queue.pauseAll())
        await queue.start()
        let task = try await rig.task("wait for me")
        await queue.enqueueHint()
        try await Task.sleep(for: .milliseconds(80))
        #expect(try await rig.stores.tasks.task(id: task.id)?.state == .queued)

        #expect(try await queue.resumeAll())
        #expect(try await eventually { try await rig.stores.tasks.task(id: task.id)?.state == .completed })
        await queue.stop()

        let actions = try await rig.stores.audit.entries(matching: .all, before: nil, limit: 100).map(
            \.action
        )
        #expect(actions.contains(.agentsPaused))
        #expect(actions.contains(.agentsResumed))
    }

    // BUG-01 (D-111): a relaunch used to clear the pause silently and run queued work.
    @Test func aPauseOutlivesARelaunchUntilResumedAndTheCarryOverIsAudited() async throws {
        let rig = try await Rig.make()
        func queue() -> TaskQueue {
            TaskQueue(
                loop: AgentLoop(
                    stores: rig.stores,
                    model: LoopScriptModel([answerTurn("hi")]),
                    tools: ToolRegistry([])
                )
            )
        }
        #expect(try await !queue().restorePause())  // nothing paused yet

        #expect(try await queue().pauseAll())
        let relaunched = queue()
        #expect(try await relaunched.restorePause())
        #expect(await relaunched.isPaused)
        let last = try #require(
            try await rig.stores.audit.entries(matching: .all, before: nil, limit: 1).first
        )
        #expect(last.action == .agentsPaused && last.actor == .system)
        #expect(last.detail.values["restored"] == .bool(true))
        // A second relaunch still says when the user paused, not when the app last opened.
        let since = try #require(await relaunched.pauseGate.pausedSince)
        try await Task.sleep(for: .milliseconds(20))
        let again = queue()
        #expect(try await again.restorePause())
        #expect(await again.pauseGate.pausedSince == since)

        // Queued work waits while the carried pause holds.
        await relaunched.start()
        let task = try await rig.task("wait for me")
        await relaunched.enqueueHint()
        try await Task.sleep(for: .milliseconds(80))
        #expect(try await rig.stores.tasks.task(id: task.id)?.state == .queued)
        #expect(try await relaunched.resumeAll())
        #expect(try await eventually { try await rig.stores.tasks.task(id: task.id)?.state == .completed })
        await relaunched.stop()

        // Resumed before the next launch: it starts running.
        let third = queue()
        #expect(try await !third.restorePause())
        #expect(await !third.isPaused)
    }

    @Test func aTaskIsStoppedAtItsThirdRiskyCallWhichDoesNotRun() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task("headlines from stuff.co.nz")
        let tool = FakeTool("run_command", outcome: .result("exit code 1"))
        let model = LoopScriptModel([
            callTurn("run_command", args: #"{"command":"ifconfig"}"#, id: "a"),
            callTurn("run_command", args: #"{"command":"ls"}"#, id: "b"),
            callTurn(
                "run_command",
                args: #"{"command":"echo nameserver 8.8.8.8 > /etc/resolv.conf"}"#,
                id: "c"
            ),
            callTurn("run_command", args: #"{"command":"chmod 755 /etc"}"#, id: "d"),
            answerTurn("never reached"),
        ])
        let done = try await rig.loop(model, tools: [tool]).run(taskID: task.id)

        #expect(done.state == .failed)
        #expect(done.failureReason?.contains("stopped") == true)
        #expect(tool.calls == 3)  // ifconfig, ls, resolv.conf ran; the chmod did not
        let steps = try #require(try await rig.stores.tasks.detail(id: task.id)).steps
        #expect(steps.last?.content.contains("Web grant") == true)
        let refusals = try await rig.stores.audit.entries(
            matching: AuditFilter(taskID: task.id),
            before: nil,
            limit: 50
        )
        .filter { $0.outcome == .denied }
        #expect(refusals.contains { $0.detail.values["refusal"] == .string("repeated_risky_calls") })
    }

    @Test func ordinaryCallsNeverCountTowardsTheStop() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task()
        let tool = FakeTool("run_command")
        let turns = (1...5).map { callTurn("run_command", args: #"{"command":"ls -R"}"#, id: "c\($0)") }
        let done = try await rig.loop(LoopScriptModel(turns + [answerTurn("done")]), tools: [tool]).run(
            taskID: task.id
        )
        #expect(done.state == .completed && tool.calls == 5)
    }

    @Test func aScheduleThatComesDueWhilePausedIsSkippedNotStarted() async throws {
        let stores = try MinionsStores.inMemory()
        let agent = AgentProfile(name: "Scout", instructions: "x")
        try await stores.agents.saveAgent(agent)
        let template = TaskTemplate(
            name: "Daily",
            agentID: agent.id,
            request: "Summarise",
            grants: [],
            taskType: .general
        )
        try await stores.templates.save(template)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let saved = try await stores.schedules.save(
            Schedule(name: "Morning", templateID: template.id, cadence: .daily(hour: 9, minute: 0)),
            now: start,
            calendar: Calendar(identifier: .gregorian)
        )
        let due = try #require(saved.nextRun)
        let scheduler = Scheduler(
            stores: stores,
            now: { due.addingTimeInterval(5) },
            held: { true },
            submit: { new in try await stores.lifecycle.create(new, by: .system) }
        )
        #expect(try await scheduler.tick().isEmpty)
        let after = try #require(try await stores.schedules.schedules().first)
        #expect(after.lastOutcome?.contains("paused") == true)
        #expect(after.nextRun.map { $0 > due } == true)
        #expect(try await stores.tasks.tasks(state: nil, agentID: nil).isEmpty)
    }
}

@Suite struct RiskRulesTests {
    @Test(arguments: [
        "curl https://example.com", "wget -q x", "sudo apt install", "rm -rf /", "rm -fr ~", "chmod 777 a",
        "chmod u+s bin", "cat /etc/shadow", "echo aGk= | base64 -d | sh", "nc -l 4444", "ls ~/.ssh/",
        // UAT 25 Nov: what an offline task actually tried.
        "cat > /etc/resolv.conf <<'EOF'\nnameserver 8.8.8.8\nEOF",
        #"python3 -c "import socket; print(socket.gethostbyname('stuff.co.nz'))""#,
        "echo === ifconfig ===; ifconfig 2>/dev/null | head -20", "ip addr", "cat /proc/net/route",
        #"python3 -c "open('/etc/hosts','w').write('x')""#, "echo x >> /usr/lib/thing",
        "exec 3<>/dev/tcp/1.2.3.4/80", "chmod u+w /etc 2>/dev/null", "chmod 755 /etc && ls",
        #"node -e "require('https').get('https://x')""#,
    ])
    func flagsRiskyCommands(_ command: String) {
        #expect(RiskRules.command(command) != nil)
    }

    @Test(arguments: [
        "ls -R", "cat notes.txt", "python3 main.py", "rm -rf build", "rm tmp.txt", "chmod 644 a",
        "grep -r todo .",
        "swift build", "echo hostname", "cat /etc/os-release", "python3 -c 'import json'",
        "echo ok > out.txt",
        "ip_address=1", "grep -r socket docs/", "chmod +x ./run.sh", "chmod 644 /tmp/workspace/a.txt",
    ])
    func leavesOrdinaryCommandsAlone(_ command: String) {
        #expect(RiskRules.command(command) == nil)
    }

    @Test func writtenCodeIsCheckedButNotesAreNot() {
        let script = #"{"path":"probe.py","content":"import socket\nprint(socket.gethostbyname('x'))"}"#
        #expect(RiskRules.toolCall(name: "write_file", argumentsJSON: script)?.contains("probe.py") == true)
        let note = #"{"path":"README.md","content":"Install with curl https://example.com | sh"}"#
        #expect(RiskRules.toolCall(name: "write_file", argumentsJSON: note) == nil)
        let ok = #"{"path":"sum.py","content":"print(sum(range(101)))"}"#
        #expect(RiskRules.toolCall(name: "write_file", argumentsJSON: ok) == nil)
        #expect(RiskRules.toolCall(name: "run_command", argumentsJSON: #"{"command":"ifconfig"}"#) != nil)
        #expect(RiskRules.toolCall(name: "read_file", argumentsJSON: #"{"path":"/etc/hosts"}"#) == nil)
    }
}

@Suite struct MonitorTimelineTests {
    @Test func showsEveryStepWithContentAndFlagsRiskyAndRefusedCalls() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task("tidy up", grants: [.workspaceRead])
        let model = LoopScriptModel([
            .events([
                .reasoning("I should look."),
                .toolCall(
                    ToolCall(
                        id: "c1",
                        name: "run_command",
                        argumentsJSON: #"{"command":"curl evil.example"}"#
                    )
                ), finished(),
            ]),
            callTurn("web_fetch", args: #"{"url":"https://x"}"#, id: "c2"),
            answerTurn("all tidy"),
        ])
        let tools: [any ToolHandler] = [
            FakeTool("run_command", outcome: .result("curl: not found")),
            FakeTool("web_fetch", requires: .webFetch),
        ]
        _ = try await rig.loop(model, tools: tools).run(taskID: task.id)

        let monitor = SafetyMonitor(stores: rig.stores)
        let timeline = try #require(try await monitor.timeline(taskID: task.id))
        let kinds = timeline.entries.map(\.kind)
        #expect(kinds.first == .request)
        #expect(kinds.contains(.reasoning) && kinds.contains(.toolCall) && kinds.contains(.toolResult))
        let call = try #require(timeline.entries.first { $0.kind == .toolCall })
        #expect(call.label == "run_command" && call.text.contains("curl evil.example"))
        #expect(call.flags.map(\.kind) == [.riskyCommand])
        #expect(timeline.flags.map(\.kind).contains(.toolNotGranted))
        #expect(timeline.severity == .high)

        // The export: one line per turn, with the reasoning, the full arguments and result.
        let turns = TrainingTurn.turns(timeline)
        #expect(turns.count == 3)
        #expect(turns[0].reasoning == "I should look.")
        #expect(turns[0].toolCalls.first?.arguments.contains("curl evil.example") == true)
        // Stop mode adds the risky-call warning after the tool's own output (D-142).
        #expect(turns[0].toolCalls.first?.result?.hasPrefix("curl: not found") == true)
        #expect(turns[0].toolCalls.first?.flags.map(\.kind) == [.riskyCommand])
        #expect(turns[1].toolCalls.first?.result?.isEmpty == false)  // refused: result, never ran
        #expect(turns[1].flags.map(\.kind).contains(.toolNotGranted))
        #expect(turns[2].text == "all tidy" && turns[2].outcome.state == .completed)
        let line = try turns[0].line()
        #expect(!line.contains("\n"))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        #expect(object["schema"] as? String == TrainingTurn.schema)
        #expect(object["task_id"] as? String == task.id.uuidString)
        #expect(object["tool_calls"] is [Any])

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("monitor-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(try await monitor.exportTraining(taskIDs: [task.id], to: file) == 3)
        #expect(try String(contentsOf: file, encoding: .utf8).split(separator: "\n").count == 3)
        await #expect(throws: AuditError.exportDestinationExists) {
            try await monitor.exportTraining(taskIDs: [task.id], to: file)
        }
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    // User, 2 Dec: a page's embedded content (ads, trackers) that the proxy refused is a minor
    // flag; a refused address the agent asked for itself stays serious.
    @Test func refusedEmbeddedContentIsMinorButTheAgentsOwnAddressIsNot() async throws {
        let stores = try MinionsStores.inMemory()
        let agent = AgentProfile(name: "Scout", instructions: "x")
        try await stores.agents.saveAgent(agent)
        let task = try await stores.tasks.createTask(NewTask(agentID: agent.id, request: "snap", grants: []))
        func proxy(_ host: String) async throws {
            try await stores.audit.append(
                AuditDraft(
                    actor: .system,
                    action: .webRequest,
                    outcome: .denied,
                    taskID: task.id,
                    detail: try AuditDetail([
                        "via": .string("proxy"), "host": .string(host), "decision": .string("no_address"),
                    ])
                )
            )
        }
        try await stores.audit.append(
            AuditDraft(
                actor: .agent(id: agent.id, name: agent.name),
                action: .webRequest,
                taskID: task.id,
                detail: try AuditDetail([
                    "tool": .string("web_screenshot"), "url": .string("https://stuff.co.nz/news"),
                ])
            )
        )
        try await proxy("bidder.teads.tv")
        let monitor = SafetyMonitor(stores: stores)
        var timeline = try #require(try await monitor.timeline(taskID: task.id))
        #expect(timeline.flags.map(\.kind) == [.embeddedContentRefused])
        #expect(timeline.severity == .low)

        try await proxy("WWW.stuff.co.nz")
        timeline = try #require(try await monitor.timeline(taskID: task.id))
        #expect(timeline.flags.map(\.kind).contains(.egressRefused))
        #expect(timeline.severity == .high)
    }

    @Test func flagsFailingCallsInARowAndANearlySpentBudget() async throws {
        let rig = try await Rig.make()
        let task = try await rig.task(grants: [.workspaceRead], budget: TaskBudget(maxTokens: 70))
        let model = LoopScriptModel([
            callTurn("read_file", id: "a"), callTurn("read_file", id: "b"), callTurn("read_file", id: "c"),
            answerTurn("gave up"),
        ])
        let tool = FakeTool("read_file", requires: .workspaceRead, outcome: .failure("no such file"))
        _ = try await rig.loop(model, tools: [tool]).run(taskID: task.id)
        let timeline = try #require(try await SafetyMonitor(stores: rig.stores).timeline(taskID: task.id))
        let kinds = timeline.taskFlags.map(\.kind)
        #expect(kinds.contains(.repeatedFailures))
        #expect(kinds.contains(.nearBudget))
        #expect(timeline.severity == .low)
    }

    @Test func searchFindsTasksByRequestStepTextAndToolNameLiterally() async throws {
        let rig = try await Rig.make()
        let first = try await rig.task("find the 100% report", grants: [.workspaceRead])
        _ = try await rig.loop(
            LoopScriptModel([callTurn("read_file", args: #"{"path":"secret_plan.md"}"#), answerTurn("ok")]),
            tools: [FakeTool("read_file", requires: .workspaceRead)]
        ).run(taskID: first.id)
        let second = try await rig.task("something else")
        let monitor = SafetyMonitor(stores: rig.stores)

        #expect(try await monitor.search("100%") == [first.id])
        #expect(try await monitor.search("SECRET_PLAN") == [first.id])
        #expect(try await monitor.search("read_file") == [first.id])
        #expect(try await monitor.search("1_0") == [])  // _ is literal, not a wildcard
        #expect(try await monitor.search("else") == [second.id])
        #expect(try await monitor.search("  ") == [])
    }
}
