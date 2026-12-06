import Foundation
import MinionsCore
import MinionsDiagnosticsFormat
import Testing

@testable import MinionsLogReaderCore

@Suite struct BundleIndexTests {
    let task = UUID()
    let run = UUID()

    func record(
        _ mono: UInt64,
        _ cat: TelemetryCategory,
        _ event: String,
        _ data: [String: DiagnosticValue] = [:]
    )
        -> BundleRecord
    {
        BundleRecord(
            file: "launch-a/\(cat.rawValue).jsonl",
            line: Int(mono),
            launch: "launch-a",
            envelope: TelemetryEnvelope(
                ts: "2026-12-04T09:00:0\(mono).000+11:00",
                mono: mono,
                cat: cat,
                event: event,
                task: task,
                run: run,
                agent: nil,
                corr: "t-1",
                data: data
            )
        )
    }

    @Test func runsGroupUnderTheirTaskWithTheirCause() {
        let index = BundleIndex(records: [
            record(1, .runs, "run_started", ["agentName": .string("Scout")]),
            record(
                2,
                .tools,
                "call",
                ["tool": .string("web_search"), "id": .string("c1"), "args": .string("{}")]
            ),
            record(
                3,
                .tools,
                "result",
                [
                    "tool": .string("web_search"), "id": .string("c1"), "outcome": .string("ok"),
                    "ms": .int(40),
                ]
            ),
            record(4, .runs, "run_ended", ["cause": .string("tool_failed"), "state": .string("failed")]),
        ])
        #expect(index.tasks.count == 1)
        let summary = try! #require(index.tasks.first)
        #expect(summary.runs.count == 1)
        #expect(summary.runs[0].agentName == "Scout")
        #expect(summary.runs[0].cause == "tool_failed")
        #expect(summary.runs[0].records.count == 4)
        #expect(index.toolCalls.count == 1)
        #expect(index.toolCalls[0].tool == "web_search")
        #expect(index.toolCalls[0].outcome == "ok")
        #expect(index.toolCalls[0].ms == 40)
        #expect(index.warnings.contains { $0.contains("1 run failed") })
    }

    @Test func anIntactAuditChainVerifiesAndATamperedOneBreaks() throws {
        var previous = AuditHash.genesis
        var entries: [AuditEntry] = []
        for n in 1...3 {
            let entry = AuditChain.seal(
                AuditDraft(actor: .user, action: .taskCreated),
                sequence: Int64(n),
                timestampMs: Int64(n),
                previousHash: previous
            )
            previous = entry.hash
            entries.append(entry)
        }
        let lines = try entries.map { String(decoding: try AuditChain.exportLine($0), as: UTF8.self) }
        let good = BundleAudit(Data((lines.joined(separator: "\n") + "\n").utf8))
        #expect(good.entries.count == 3)
        #expect(good.verification?.isIntact == true)

        var tampered = entries
        tampered[1].outcome = .error
        let badLines = try tampered.map { String(decoding: try AuditChain.exportLine($0), as: UTF8.self) }
        let bad = BundleAudit(Data(badLines.joined(separator: "\n").utf8))
        #expect(bad.verification?.firstBreak?.sequence == 2)
    }
}

@Suite struct ModelSeriesTests {
    func generated(_ mono: UInt64, _ data: [String: DiagnosticValue]) -> BundleRecord {
        BundleRecord(
            file: "launch-a/model.jsonl",
            line: Int(mono),
            launch: "launch-a",
            envelope: TelemetryEnvelope(
                ts: "t",
                mono: mono,
                cat: .model,
                event: "generated",
                task: nil,
                run: nil,
                agent: nil,
                corr: nil,
                data: data
            )
        )
    }

    @Test func eachGenerationBecomesAPointWithItsSpeeds() {
        let index = BundleIndex(records: [
            generated(
                2_000_000_000,
                [
                    "model": .string("qwen"), "completionTokens": .int(200), "promptTokens": .int(1000),
                    "decodeSeconds": .double(4), "promptSeconds": .double(0.5), "ms": .int(4600),
                    "waitedForSlot": .bool(true),
                ]
            ),
            // No timings (an engine that doesn't report them): tokens only, no speeds.
            generated(
                3_000_000_000,
                [
                    "model": .string("qwen"), "completionTokens": .int(10), "promptTokens": .int(50),
                    "decodeSeconds": .double(-1), "promptSeconds": .double(-1), "ms": .int(100),
                ]
            ),
        ])
        #expect(index.generations.count == 2)
        let first = index.generations[0]
        #expect(first.seconds == 2)
        #expect(first.model == "qwen")
        #expect(first.completionTokens == 200)
        #expect(first.decodeTokensPerSecond == 50)
        #expect(first.promptTokensPerSecond == 2000)
        #expect(first.waitedForSlot)
        #expect(index.generations[1].decodeTokensPerSecond == nil)
    }
}
