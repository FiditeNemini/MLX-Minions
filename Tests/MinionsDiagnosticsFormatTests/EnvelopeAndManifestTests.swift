import Foundation
import MinionsDiagnosticsFormat
import Testing

// tel-format (debug-telemetry spec §4, §5, §7 step 1): the record and bundle formats the telemetry
// build writes and the Log Reader reads.
struct EnvelopeTests {
    @Test func anEnvelopeIsOneLineWithEveryKeyAndRoundTrips() throws {
        let task = UUID()
        let event = TelemetryEnvelope(
            ts: "2026-12-03T09:05:29.661+11:00",
            mono: 123_456_789,
            cat: .scheduler,
            event: "task_failed",
            task: task,
            corr: "c-1",
            data: ["reason": .string("paused"), "slots": .int(2), "ok": .bool(false), "x": .null]
        )
        let line = try event.jsonLine()
        #expect(!line.contains("\n"))
        // Absent ids are written as null, so every record has the same keys (spec §4).
        #expect(line.contains(#""run":null"#) && line.contains(#""agent":null"#))
        #expect(line.hasPrefix(#"{"v":1,"#))
        #expect(try TelemetryEnvelope(jsonLine: line) == event)
    }

    @Test func anUnknownVersionOrCategoryIsRejected() {
        #expect(throws: (any Error).self) {
            try TelemetryEnvelope(
                jsonLine:
                    #"{"v":2,"ts":"t","mono":1,"cat":"runs","event":"e","task":null,"run":null,"agent":null,"corr":null,"data":{}}"#
            )
        }
        #expect(throws: (any Error).self) {
            try TelemetryEnvelope(
                jsonLine:
                    #"{"v":1,"ts":"t","mono":1,"cat":"nope","event":"e","task":null,"run":null,"agent":null,"corr":null,"data":{}}"#
            )
        }
    }

    @Test func categoriesNameTheirFiles() {
        #expect(TelemetryCategory.scheduler.fileName == "scheduler.jsonl")
        #expect(TelemetryCategory.oslog.fileName == "oslog.jsonl")
        #expect(
            TelemetryCategory.transcripts.fileName(
                task: UUID(uuidString: "5BAE445E-0000-0000-0000-000000000001")
            )
                == "transcripts/5BAE445E-0000-0000-0000-000000000001.jsonl"
        )
    }

    @Test func nestedValuesRoundTrip() throws {
        let value: DiagnosticValue = .object([
            "list": .array([.int(1), .double(2.5), .string("a")]), "nested": .object(["b": .bool(true)]),
        ])
        let data = try JSONEncoder().encode(value)
        #expect(try JSONDecoder().decode(DiagnosticValue.self, from: data) == value)
    }
}

struct ManifestTests {
    func manifest(files: [String: Data]) -> BundleManifest {
        BundleManifest(
            app: .init(version: "0.1.4", build: "283", gitSHA: "abc1234", configuration: "Telemetry"),
            system: .init(macOS: "26.3", chip: "Apple M3 Max"),
            launches: ["L1"],
            timeRange: .init(start: "2026-12-03T09:00:00Z", end: "2026-12-03T10:00:00Z"),
            files: files.keys.sorted().map { BundleManifest.entry(path: $0, contents: files[$0]!) }
        )
    }

    @Test func aManifestRoundTripsAndCountsRecords() throws {
        let runs = Data("{\"a\":1}\n{\"a\":2}\n".utf8)
        let m = manifest(files: ["L1/runs.jsonl": runs])
        #expect(m.schemaVersion == BundleManifest.currentSchema)
        #expect(m.files[0].records == 2 && m.files[0].bytes == runs.count)
        #expect(m.files[0].sha256.count == 64)
        let decoded = try JSONDecoder().decode(BundleManifest.self, from: try JSONEncoder().encode(m))
        #expect(decoded == m)
        #expect(!decoded.redacted)
    }

    @Test func verificationFindsChangedAndMissingFiles() {
        let a = Data("one\n".utf8)
        let b = Data("two\n".utf8)
        let m = manifest(files: ["L1/a.jsonl": a, "L1/b.jsonl": b])
        let results = m.verify { path in
            switch path {
            case "L1/a.jsonl": a
            case "L1/b.jsonl": Data("tampered\n".utf8)
            default: nil
            }
        }
        #expect(results == ["L1/a.jsonl": .ok, "L1/b.jsonl": .hashMismatch])
        let missing = m.verify { $0 == "L1/a.jsonl" ? a : nil }
        #expect(missing["L1/b.jsonl"] == .missing)
    }

    // Zip-slip (spec §6): entries with .., absolute paths or odd characters never leave the folder.
    @Test func bundlePathsStayInsideTheBundle() {
        for good in ["manifest.json", "L1/runs.jsonl", "L1/transcripts/x.jsonl", "metrickit/p.json"] {
            #expect(BundlePath.isSafe(good), "\(good)")
        }
        for bad in [
            "", "/etc/passwd", "../x", "a/../../b", "a/..", "./a", "a//b", "a\\b", "a/\u{0}b", "~/x",
            String(repeating: "a/", count: 20) + "x",
        ] {
            #expect(!BundlePath.isSafe(bad), "\(bad)")
        }
    }
}
