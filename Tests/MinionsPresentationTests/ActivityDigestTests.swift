import Foundation
import MinionsCore
import MinionsEngine
import MinionsPresentation
import Testing

// BUG-07: the feedback report said "no recent activity, no problems" with 81 audit entries,
// 3 failed runs and agents paused. It now reads the app's own records.
struct ActivityDigestTests {
    private func entry(
        _ seq: Int64,
        _ action: AuditAction,
        _ outcome: AuditOutcome,
        _ detail: [String: AuditValue]
    )
        throws -> AuditEntry
    {
        AuditEntry(
            sequence: seq,
            timestampMs: 1_000,
            actor: .system,
            action: action,
            outcome: outcome,
            taskID: nil,
            parentSequence: nil,
            detail: try AuditDetail(detail),
            previousHash: .genesis,
            hash: .genesis
        )
    }

    @Test func pausedAgentsQueuedWorkAndErrorsAreProblems() throws {
        let entries = [
            try entry(
                3,
                .toolCall,
                .error,
                ["tool": .string("search_task_history"), "error": .string("not_found")]
            ),
            try entry(
                2,
                .toolCall,
                .error,
                ["tool": .string("search_task_history"), "error": .string("not_found")]
            ),
            try entry(
                1,
                .runFinished,
                .error,
                ["from": .string("queued"), "to": .string("failed"), "reason": .string("interrupted")]
            ),
            try entry(0, .taskCreated, .ok, [:]),
        ]
        let section = ActivityDigest.section(
            entries: entries,
            pausedSince: nil,
            paused: true,
            queue: .init(queued: 1, running: 0),
            bench: nil
        )
        let lines = section.items.map { "\($0.key)=\($0.value)" }
        #expect(lines.contains("Error=tool_call search_task_history: not_found ×2"))
        #expect(lines.contains("Error=run_finished: interrupted ×1"))
        #expect(section.items.first { $0.key == "Agents" }?.status == .fail)
        #expect(section.items.first { $0.key == "Queue" }?.status == .warn)
    }

    @Test func aQuietAppSaysSoAndABenchmarkShowsWhatDidntRun() throws {
        let json = #"""
            {"suite":"general","repeats":1,"configs":["app"],"skipped":[],
             "runs":[
              {"name":"plain_answer","taskType":"general","holdOut":false,"config":0,"repeat":0,"pass":true,
               "wallMS":1800,"decodeMS":1700,"toolCalls":0,"batch":0,"batchMS":1800,"completionTokens":125},
              {"name":"read_find","taskType":"general","holdOut":false,"config":0,"repeat":0,"pass":false,
               "error":"could not start","wallMS":0,"decodeMS":0,"toolCalls":0,"batch":1,"batchMS":0}],
             "summaries":[{"runs":2,"passes":1,"holdOutRuns":0,"holdOutPasses":0}]}
            """#
        let report = try JSONDecoder().decode(BenchReport.self, from: Data(json.utf8))
        let section = ActivityDigest.section(
            entries: [try entry(0, .taskCreated, .ok, [:])],
            pausedSince: nil,
            paused: false,
            queue: .init(queued: 0, running: 0),
            bench: report
        )
        let lines = section.items.map { "\($0.key)=\($0.value)" }
        #expect(lines.contains("Agents=running"))
        #expect(lines.contains("Errors=none in the last 1 audit entries"))
        #expect(lines.contains("Latest benchmark=general: 1/2 passed, 1 didn't run"))
    }
}

// BUG-07: cited excerpts are listed at the end of the draft.
@Test func aDraftListsTheExcerptsItCites() {
    let excerpts = [
        HelpChunk(id: "a", document: "Guide", heading: "Pause", text: "x"),
        HelpChunk(id: "b", document: "Guide", heading: "Models", text: "y"),
        HelpChunk(id: "c", document: "Guide", heading: "Benchmarks", text: "z"),
    ]
    let out = FeedbackPrompt.withSources("Resume the agents [1]. Re-run the suite [3].", excerpts: excerpts)
    #expect(out.hasSuffix("## Sources\n[1] \(excerpts[0].title)\n[3] \(excerpts[2].title)\n"))
    #expect(FeedbackPrompt.withSources("Nothing cited.", excerpts: excerpts) == "Nothing cited.")
}
