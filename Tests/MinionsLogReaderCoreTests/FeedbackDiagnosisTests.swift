import Foundation
import MinionsCore
import Testing

@testable import MinionsLogReaderCore

/// D-130: release builds have no telemetry; the reader diagnoses from a Feedback report and an
/// audit export instead.
struct FeedbackDiagnosisTests {
    let fm = FileManager.default
    let report = """
        # MLX-Minions feedback — Problem

        _Generated on this Mac by MLX-Minions._

        ## In my words

        Tasks with the Sandbox fail straight away.

        ## Diagnostics

        ### App
        - **Version**: 0.1.6 (313, 4e869dc)
        ### Sandbox
        - ⚠︎ **Apple Container**: the container service isn't running
        """

    func write(_ name: String, _ data: Data) throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent("fb-\(UUID().uuidString)-\(name)")
        try data.write(to: url)
        return url
    }

    func auditExport() throws -> Data {
        var previous = AuditHash.genesis
        var data = Data()
        let task = UUID()
        for (i, draft) in [
            AuditDraft(actor: .user, action: .taskCreated, taskID: task),
            AuditDraft(actor: .system, action: .runStarted, taskID: task),
            AuditDraft(actor: .system, action: .runFinished, outcome: .error, taskID: task),
        ].enumerated() {
            let entry = AuditChain.seal(
                draft,
                sequence: Int64(i + 1),
                timestampMs: 1_000 * Int64(i),
                previousHash: previous
            )
            previous = entry.hash
            data += try AuditChain.exportLine(entry) + Data("\n".utf8)
        }
        return data
    }

    @Test func aReportGivesItsVersionBuildAndCommit() throws {
        let url = try write("report.md", Data(report.utf8))
        defer { try? fm.removeItem(at: url) }
        let evidence = try FeedbackEvidence.open([url])
        #expect(evidence.version == "0.1.6" && evidence.build == "313" && evidence.commit == "4e869dc")
        #expect(FeedbackEvidence.parseVersion("- **Version**: 0.1.5 (307)\n").build == "307")
        #expect(FeedbackEvidence.parseVersion("- **Version**: 0.1.5 (307)\n").commit == nil)
    }

    @Test func otherFilesAreRefused() throws {
        let notes = try write("notes.md", Data("# Shopping list\n".utf8))
        let junk = try write("x.jsonl", Data("{\"a\":1}\n".utf8))
        defer {
            try? fm.removeItem(at: notes)
            try? fm.removeItem(at: junk)
        }
        #expect(throws: FeedbackEvidence.OpenError.self) { try FeedbackEvidence.open([notes]) }
        #expect(throws: FeedbackEvidence.OpenError.self) { try FeedbackEvidence.open([junk]) }
        #expect(throws: FeedbackEvidence.OpenError.nothing) { try FeedbackEvidence.open([]) }
    }

    @Test func theToolsReadTheReportAndTheAuditLog() throws {
        let r = try write("report.md", Data(report.utf8))
        let a = try write("audit.jsonl", try auditExport())
        defer {
            try? fm.removeItem(at: r)
            try? fm.removeItem(at: a)
        }
        let evidence = try FeedbackEvidence.open([a, r])
        #expect(evidence.audit?.verification?.isIntact == true)
        let tools = DiagnosisTools(feedback: evidence, library: nil)
        #expect(tools.specs.map(\.name) == ["read_report", "search_report", "search_audit", "read_audit"])
        #expect(
            tools.run(ToolCall(id: "1", name: "search_report", argumentsJSON: #"{"text":"container"}"#))
                .contains("container service isn't running")
        )
        #expect(
            tools.run(ToolCall(id: "2", name: "read_report", argumentsJSON: "{}")).contains("Sandbox fail")
        )
        let found = tools.run(ToolCall(id: "3", name: "search_audit", argumentsJSON: #"{"text":"error"}"#))
        #expect(found.hasPrefix("1 entry") && found.contains("#3"))
        #expect(
            tools.run(
                ToolCall(id: "4", name: "read_audit", argumentsJSON: #"{"sequence":2,"before":1,"after":0}"#)
            ).contains("#2  <<")
        )
        #expect(
            tools.run(ToolCall(id: "5", name: "search_records", argumentsJSON: #"{"text":"x"}"#)).hasPrefix(
                "Error"
            )
        )
    }

    @Test func theBriefingAndPromptSayItIsAReleaseBuild() async throws {
        let r = try write("report.md", Data(report.utf8))
        defer { try? fm.removeItem(at: r) }
        let tools = DiagnosisTools(feedback: try FeedbackEvidence.open([r]), library: nil)
        let brief = Diagnosis.briefing(tools)
        #expect(brief.contains("- App: 0.1.6, build 313, commit 4e869dc"))
        #expect(brief.contains("Audit export: none"))
        #expect(brief.contains("Tasks with the Sandbox fail straight away."))
        let model = ScriptedModel(turns: [.init(text: "## Summary\nThe container service is off.", calls: [])]
        )
        for try await _ in Diagnosis.run(model: model, tools: tools, question: "Why?") {}
        let requests = await model.requests
        #expect(requests[0].messages[0].content.hasSuffix(Diagnosis.feedbackPrompt))
    }
}
