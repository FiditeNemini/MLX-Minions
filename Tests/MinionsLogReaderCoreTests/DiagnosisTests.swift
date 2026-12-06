import Foundation
import MinionsCore
import MinionsEngine
import Testing

@testable import MinionsLogReaderCore

/// D-128: the reader's diagnosis: a source snapshot the model can search and read, read-only
/// tools over the bundle, and the loop that runs a chosen model until it writes the report.
extension LogReaderCoreTests {
    func makeSource() throws -> URL {
        let root = fm.temporaryDirectory.appendingPathComponent("source-\(UUID().uuidString)")
        let files = [
            "Sources/MinionsEngine/AgentLoop.swift":
                "struct AgentLoop {\n    func end() {\n        DebugTelemetry.record(TelemetryEvent(\"runs\", \"run_ended\"))\n    }\n}\n",
            "docs/dev/architecture.md": "# Architecture\nThe agent loop ends runs.\n",
            "SOURCE_COMMIT": "abc1234\n",
            "Sources/blob.bin": "not text",
        ]
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        try fm.createSymbolicLink(
            at: root.appendingPathComponent("Sources/outside.swift"),
            withDestinationURL: URL(fileURLWithPath: "/etc/hosts")
        )
        return root
    }

    @Test func theSourceLibraryServesOnlyItsOwnTextFiles() throws {
        let root = try makeSource()
        defer { try? fm.removeItem(at: root) }
        let library = try #require(SourceLibrary(root: root))
        #expect(library.commit == "abc1234")
        #expect(library.files == ["Sources/MinionsEngine/AgentLoop.swift", "docs/dev/architecture.md"])
        let found = library.search("RUN_ENDED")
        #expect(
            found.hits == [
                .init(
                    path: "Sources/MinionsEngine/AgentLoop.swift",
                    line: 3,
                    text: "DebugTelemetry.record(TelemetryEvent(\"runs\", \"run_ended\"))"
                )
            ]
        )
        #expect(library.search("run", under: "docs").hits.map(\.path) == ["docs/dev/architecture.md"])
        let text = try library.read("./Sources/MinionsEngine/AgentLoop.swift", from: 2, count: 2)
        #expect(text.contains("lines 2-3 of 6") && text.contains("2\t    func end() {"))
        #expect(throws: SourceLibrary.Problem.self) { try library.read("../../etc/hosts") }
        #expect(throws: SourceLibrary.Problem.self) { try library.read("Sources/outside.swift") }
    }

    @Test func theToolsReadTheBundleAndRefuseBadArguments() throws {
        let (zip, base) = try makeBundle()
        defer { try? fm.removeItem(at: base) }
        let bundle = try DebugBundleReader.open(zip)
        defer { bundle.discard() }
        let tools = DiagnosisTools(bundle: bundle, library: nil)
        #expect(tools.specs.map(\.name) == ["search_records", "read_records", "read_bundle_file"])
        let found = tools.run(
            ToolCall(id: "1", name: "search_records", argumentsJSON: #"{"category":"runs","text":"ended"}"#)
        )
        #expect(found.hasPrefix("1 record match") && found.contains("launch-a/runs.jsonl:1 "))
        let around = tools.run(
            ToolCall(
                id: "2",
                name: "read_records",
                argumentsJSON: #"{"file":"launch-a/runs.jsonl","line":2,"before":1}"#
            )
        )
        #expect(around.contains("launch-a/runs.jsonl:1") && around.contains("launch-a/runs.jsonl:2  <<"))
        #expect(tools.run(ToolCall(id: "3", name: "search_records", argumentsJSON: "{}")).hasPrefix("Error"))
        #expect(
            tools.run(ToolCall(id: "4", name: "search_records", argumentsJSON: #"{"category":"nope"}"#))
                .hasPrefix("Error")
        )
        #expect(
            tools.run(ToolCall(id: "5", name: "read_bundle_file", argumentsJSON: #"{"path":"../x"}"#))
                .hasPrefix("Error")
        )
        #expect(
            tools.run(ToolCall(id: "6", name: "read_bundle_file", argumentsJSON: #"{"path":"README.txt"}"#))
                .contains("not redacted")
        )
        #expect(
            tools.run(ToolCall(id: "7", name: "search_source", argumentsJSON: #"{"text":"x"}"#)).hasPrefix(
                "Error"
            )
        )
        #expect(tools.run(ToolCall(id: "8", name: "rm", argumentsJSON: "{}")).hasPrefix("Error"))
        #expect(tools.run(ToolCall(id: "9", name: "search_records", argumentsJSON: "[1]")).hasPrefix("Error"))
    }

    @Test func theBriefingSaysWhatTheBundleIsAndWhetherTheSourceMatches() throws {
        let (zip, base) = try makeBundle()
        let root = try makeSource()
        defer {
            try? fm.removeItem(at: base)
            try? fm.removeItem(at: root)
        }
        let bundle = try DebugBundleReader.open(zip)
        defer { bundle.discard() }
        let brief = Diagnosis.briefing(DiagnosisTools(bundle: bundle, library: SourceLibrary(root: root)))
        #expect(brief.contains("MLX-Minions 0.1.4 (build 300, commit abc"))
        #expect(brief.contains("Integrity: every file matches the manifest"))
        // The test bundle's commit is "abc": too short to match the snapshot's.
        #expect(brief.contains("**not the bundle's commit**"))
        #expect(Diagnosis.sameCommit("abc1234-dirty", "abc1234"))
        #expect(!Diagnosis.sameCommit("abc1234", "def5678"))
    }

    @Test func theLoopRunsToolsUntilTheModelAnswers() async throws {
        let (zip, base) = try makeBundle()
        defer { try? fm.removeItem(at: base) }
        let bundle = try DebugBundleReader.open(zip)
        defer { bundle.discard() }
        let model = ScriptedModel(turns: [
            .init(
                text: "Looking.",
                calls: [ToolCall(id: "a", name: "search_records", argumentsJSON: #"{"text":"run_ended"}"#)]
            ),
            .init(text: "## Summary\nThe run ended.", calls: []),
        ])
        var events: [Diagnosis.Event] = []
        for try await event in Diagnosis.run(
            model: model,
            tools: DiagnosisTools(bundle: bundle, library: nil),
            question: Diagnosis.defaultQuestion
        ) {
            events.append(event)
        }
        #expect(events.last == .finished(report: "## Summary\nThe run ended."))
        #expect(events.contains(.toolCall(name: "search_records", arguments: #"{"text":"run_ended"}"#)))
        #expect(events.contains(.notesEnded))
        let requests = await model.requests
        #expect(requests.count == 2)
        #expect(requests[0].messages.first?.content == Diagnosis.systemPrompt)
        #expect(requests[1].messages.last?.role == .tool)
        #expect(requests[1].messages.last?.content.contains("launch-a/runs.jsonl:1 ") == true)
    }

    @Test func theLastStepAsksForTheReportWithoutTools() async throws {
        let (zip, base) = try makeBundle()
        defer { try? fm.removeItem(at: base) }
        let bundle = try DebugBundleReader.open(zip)
        defer { bundle.discard() }
        let call = ToolCall(id: "a", name: "search_records", argumentsJSON: #"{"text":"run"}"#)
        let model = ScriptedModel(turns: [.init(text: "", calls: [call]), .init(text: "Report.", calls: [])])
        for try await _ in Diagnosis.run(
            model: model,
            tools: DiagnosisTools(bundle: bundle, library: nil),
            question: "Why?",
            maxSteps: 2
        ) {}
        let requests = await model.requests
        #expect(requests[1].tools.isEmpty)
        #expect(requests[1].messages.last?.content.contains("last tool call") == true)
    }

    @Test func anEmptyAnswerIsAskedAgainWithoutThinking() async throws {
        let (zip, base) = try makeBundle()
        defer { try? fm.removeItem(at: base) }
        let bundle = try DebugBundleReader.open(zip)
        defer { bundle.discard() }
        let model = ScriptedModel(turns: [
            .init(text: "  ", calls: []), .init(text: "## Summary\nOK.", calls: []),
        ])
        var events: [Diagnosis.Event] = []
        for try await event in Diagnosis.run(
            model: model,
            tools: DiagnosisTools(bundle: bundle, library: nil),
            question: "Why?"
        ) {
            events.append(event)
        }
        #expect(events.contains(.emptyAnswer))
        #expect(events.last == .finished(report: "## Summary\nOK."))
        let requests = await model.requests
        #expect(requests[0].enableThinking == nil && requests[1].enableThinking == false)
    }

    @Test func compactionShortensTheOldestToolResultsFirst() {
        var messages = [
            ChatMessage(role: .system, content: "s"),
            ChatMessage(role: .tool, content: String(repeating: "a", count: 5_000), toolCallID: "1"),
            ChatMessage(role: .tool, content: String(repeating: "b", count: 5_000), toolCallID: "2"),
            ChatMessage(role: .assistant, content: "next"),
            ChatMessage(role: .tool, content: String(repeating: "c", count: 5_000), toolCallID: "3"),
        ]
        #expect(Diagnosis.compact(&messages, budget: 11_000) == 1)
        #expect(messages[1].content.contains("shortened"))
        #expect(messages[2].content.count == 5_000)
        #expect(messages[4].content.count == 5_000)
    }
}

/// A model that plays back fixed turns and keeps the requests it was sent.
actor ScriptedModel: ChatModel {
    struct Turn: Sendable {
        var text: String
        var calls: [ToolCall]
    }

    nonisolated let modelName = "scripted"
    private var turns: [Turn]
    private(set) var requests: [GenerationRequest] = []

    init(turns: [Turn]) { self.turns = turns }

    private func next(_ request: GenerationRequest) -> Turn {
        requests.append(request)
        return turns.isEmpty ? Turn(text: "done", calls: []) : turns.removeFirst()
    }

    nonisolated func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                let turn = await self.next(request)
                if !turn.text.isEmpty { continuation.yield(.text(turn.text)) }
                for call in turn.calls { continuation.yield(.toolCall(call)) }
                continuation.finish()
            }
        }
    }

    nonisolated func contextWindow(for modelID: String?) async -> Int? { 32_768 }
}

extension LogReaderCoreTests {
    @Test func theModelsFolderGivesEnginesAndMLXModelsQwen4First() throws {
        let root = fm.temporaryDirectory.appendingPathComponent("models-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let engine = root.appendingPathComponent("lab-box")
        try fm.createDirectory(at: engine, withIntermediateDirectories: true)
        try ExternalEngineSpec(
            flavour: .openAI,
            address: "192.168.1.20:8000",
            model: "qwen-coder",
            contextWindow: 65_536
        )
        .encoded().write(to: engine.appendingPathComponent(ExternalEngineSpec.fileName))
        // D-137: MLX models run in the reader itself; Qwen4 first, then Inkling 2, then the rest.
        for (folder, type) in [
            ("Ornith-9B-MLX", "qwen3_5"), ("Inkling-2-Mini", "inkling2"), ("Qwen4-35B-A3B", "qwen4_moe"),
        ] {
            let dir = root.appendingPathComponent(folder)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(#"{"model_type": "\#(type)"}"#.utf8).write(to: dir.appendingPathComponent("config.json"))
            try Data().write(to: dir.appendingPathComponent("model.safetensors"))
        }
        let gguf = root.appendingPathComponent("Big-GGUF")
        try fm.createDirectory(at: gguf, withIntermediateDirectories: true)
        try Data().write(to: gguf.appendingPathComponent("big.gguf"))
        try fm.createDirectory(
            at: root.appendingPathComponent("Half-Downloaded"),
            withIntermediateDirectories: true
        )
        let found = DiagnosisModels.installed(in: root)
        #expect(found.engines.map(\.model) == ["qwen-coder"])
        #expect(found.engines.first?.endpoint.absoluteString == "http://192.168.1.20:8000/v1")
        #expect(found.engines.first?.contextWindow == 65_536)
        // GGUF folders and folders without weights aren't offered.
        #expect(found.mlx.map(\.model) == ["Qwen4-35B-A3B", "Inkling-2-Mini", "Ornith-9B-MLX"])
        #expect(found.mlx.allSatisfy { $0.mlxFolder != nil && $0.source == "MLX in this app" })
        #expect(found.mlx.first?.mlxFolder?.hasSuffix("/Qwen4-35B-A3B") == true)
        #expect(throws: DiagnosisModelChoice.NeedsLocalModel.self) { _ = try found.mlx[0].chatModel() }
        #expect(DiagnosisModels.isEmbedding("text-embedding-nomic") && !DiagnosisModels.isEmbedding("qwen3"))
        #expect(throws: Never.self) { _ = try found.engines[0].chatModel() }
    }
}

/// D-128 live check, opt-in: diagnose a real bundle with a real model and write the report.
///   MINIONS_DIAGNOSE_BUNDLE=… MINIONS_DIAGNOSE_MODEL=… [MINIONS_DIAGNOSE_ENDPOINT=127.0.0.1:1234]
///   [MINIONS_DIAGNOSE_SOURCE=<snapshot folder>] [MINIONS_DIAGNOSE_REPORT=<file.md>]
///   swift test --filter liveDiagnosis
extension LogReaderCoreTests {
    /// D-130: MINIONS_DIAGNOSE_FEEDBACK=<report.md>[,<audit.jsonl>] diagnoses a release build instead.
    @Test(
        .enabled(
            if: ProcessInfo.processInfo.environment["MINIONS_DIAGNOSE_BUNDLE"] != nil
                || ProcessInfo.processInfo.environment["MINIONS_DIAGNOSE_FEEDBACK"] != nil
        )
    )
    func liveDiagnosis() async throws {
        let env = ProcessInfo.processInfo.environment
        let bundle = try env["MINIONS_DIAGNOSE_BUNDLE"].map {
            try DebugBundleReader.open(URL(fileURLWithPath: $0))
        }
        defer { bundle?.discard() }
        let feedback = try env["MINIONS_DIAGNOSE_FEEDBACK"].map {
            try FeedbackEvidence.open($0.split(separator: ",").map { URL(fileURLWithPath: String($0)) })
        }
        let endpoint = try #require(
            EndpointAddress.normalize(env["MINIONS_DIAGNOSE_ENDPOINT"] ?? "127.0.0.1:1234")
        )
        let choice = DiagnosisModelChoice(
            model: env["MINIONS_DIAGNOSE_MODEL"] ?? "",
            source: "live",
            endpoint: endpoint
        )
        let library = env["MINIONS_DIAGNOSE_SOURCE"].flatMap { SourceLibrary(root: URL(fileURLWithPath: $0)) }
        var log = "# Live diagnosis (\(choice.model))\n\n"
        var report = ""
        let started = Date()
        for try await event in Diagnosis.run(
            model: try choice.chatModel(),
            modelID: choice.model,
            tools: bundle.map { DiagnosisTools(bundle: $0, library: library) }
                ?? DiagnosisTools(feedback: feedback!, library: library),
            question: env["MINIONS_DIAGNOSE_QUESTION"] ?? Diagnosis.defaultQuestion,
            maxSteps: Int(env["MINIONS_DIAGNOSE_STEPS"] ?? "") ?? 30,
            contextTokens: Int(env["MINIONS_DIAGNOSE_CONTEXT"] ?? "") ?? 32_768
        ) {
            switch event {
            case .toolCall(let name, let args): log += "- tool \(name) \(args)\n"
            case .compacted(let n): log += "- compacted \(n)\n"
            case .finished(let text): report = text
            default: break
            }
        }
        log += "\n\(Int(Date().timeIntervalSince(started)))s\n\n---\n\n" + report
        if let path = env["MINIONS_DIAGNOSE_REPORT"] {
            try Data(log.utf8).write(to: URL(fileURLWithPath: path))
        }
        #expect(!report.isEmpty)
    }
}
