#if MINIONS_DEBUG_TELEMETRY
    import Foundation
    import MinionsCore
    import MinionsDiagnosticsFormat
    @testable import MinionsEngine
    import MinionsStore
    import MinionsTelemetry
    import Testing

    // tel-instrument (spec §4, §7.3, D-118): one task through the queue, the loop, a tool and the
    // web leaves records in each category, tied together by the task id and its `corr`. Runs only
    // in a telemetry build (Scripts/validate.sh); other tests may record at the same time, so every
    // check filters by this test's task.
    @Suite(.serialized) struct EngineTelemetryTests {
        private static func records(_ folder: URL, _ file: String, task: UUID) throws -> [TelemetryEnvelope] {
            let url = folder.appendingPathComponent(file)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
            return try text.split(separator: "\n").map { try TelemetryEnvelope(jsonLine: String($0)) }
                .filter { $0.task == task }
        }

        @Test func aTaskLeavesSchedulerRunToolModelWebAndTranscriptRecords() async throws {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("minions-telemetry-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let recorder = TelemetryRecorder(root: root, launchID: "test")
            let previous = TelemetryRecorder.current
            TelemetryRecorder.current = recorder
            defer { TelemetryRecorder.current = previous }

            let stores = try MinionsStores.inMemory()
            let agent = AgentProfile(
                name: "Scout",
                instructions: "Be brief.",
                allowedCapabilities: [.webSearch]
            )
            try await stores.agents.saveAgent(agent)
            let sessions = WebSessions(fetcher: StubWeb(results: []), audit: stores.audit)
            await sessions.setEnabled(true)
            let loop = AgentLoop(
                stores: stores,
                model: LoopScriptModel([
                    callTurn("web_search", args: #"{"query":"swift telemetry"}"#),
                    answerTurn("nothing found"),
                ]),
                tools: ToolRegistry(WebTools.all(sessions: sessions, audit: stores.audit)),
                webSessions: sessions
            )
            let queue = TaskQueue(loop: loop)
            await queue.setWebAccess(true)
            // Not started: the test runs the task itself, so the queue only records the submit.
            let task = try await queue.submit(
                NewTask(agentID: agent.id, request: "look it up", grants: [.webSearch])
            )
            let done = try await loop.run(taskID: task.id)
            #expect(done.state == .completed)
            recorder.flush()
            let folder = recorder.launchFolder

            let scheduler = try Self.records(folder, "scheduler.jsonl", task: task.id)
            #expect(scheduler.map(\.event) == ["submitted"])
            #expect(scheduler.first?.corr == EngineTelemetry.correlation(task.id))

            let runs = try Self.records(folder, "runs.jsonl", task: task.id)
            #expect(runs.first?.event == "run_started")
            #expect(runs.filter { $0.event == "turn" }.count == 2)
            let ended = try #require(runs.last)
            #expect(ended.event == "run_ended")
            #expect(ended.data["cause"] == .string("completed"))
            #expect(Set(runs.compactMap(\.run)).count == 1)

            let tools = try Self.records(folder, "tools.jsonl", task: task.id)
            #expect(tools.map(\.event) == ["call", "result"])
            #expect(tools.first?.data["args"] == .string(#"{"query":"swift telemetry"}"#))
            #expect(tools.last?.data["outcome"] == .string("ok"))

            let model = try Self.records(folder, "model.jsonl", task: task.id)
            #expect(model.filter { $0.event == "generated" }.count == 2)

            let web = try Self.records(folder, "web.jsonl", task: task.id)
            #expect(web.map(\.event) == ["session_opened", "search", "session_closed"])
            #expect(web[1].data["query"] == .string("swift telemetry"))

            let transcript = try Self.records(
                folder,
                "transcripts/\(task.id.uuidString).jsonl",
                task: task.id
            )
            #expect(transcript.map(\.event) == ["context", "assistant", "tool", "assistant"])
            #expect(transcript.last?.data["text"] == .string("nothing found"))
        }

        @Test func longTextIsCutAtACharacterBoundaryAndSaysHowMuchWasLeftOut() {
            #expect(EngineTelemetry.cut("short", limit: 10) == "short")
            // "é" is two bytes: four of them don't fit in 7, three do.
            #expect(EngineTelemetry.cut("éééé", limit: 7) == "ééé…[2 more bytes]")
        }
    }
#endif
