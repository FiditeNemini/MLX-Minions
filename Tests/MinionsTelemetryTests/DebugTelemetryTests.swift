import Foundation
import MinionsTelemetry
import Testing

#if MINIONS_DEBUG_TELEMETRY
    import MinionsDiagnosticsFormat
#endif

// tel-recorder (debug-telemetry spec §3.3, §4, §7 step 2). The normal gate runs the first suite;
// `Scripts/validate.sh` also builds with MINIONS_DEBUG_TELEMETRY=1 and runs the recorder suite.
struct DebugTelemetryShimTests {
    @Test func aNormalBuildNeverBuildsTheEvent() {
        #if !MINIONS_DEBUG_TELEMETRY
            #expect(!DebugTelemetry.isCompiledIn)
            var built = false
            func make() -> TelemetryEvent {
                built = true
                return TelemetryEvent("runs", "started")
            }
            DebugTelemetry.record(make())
            DebugTelemetry.flush()
            #expect(!built)
            // tel-build: starting is a no-op too: no recorder, no folder.
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "tel-\(UUID().uuidString)"
            )
            #expect(DebugTelemetry.start(root: root) == nil)
            #expect(!FileManager.default.fileExists(atPath: root.path))
        #else
            #expect(DebugTelemetry.isCompiledIn)
        #endif
    }
}

#if MINIONS_DEBUG_TELEMETRY
    @Suite(.serialized) struct TelemetryRecorderTests {
        func folder() throws -> URL {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(
                "tel-\(UUID().uuidString)"
            )
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        func records(_ url: URL) throws -> [TelemetryEnvelope] {
            try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map {
                try TelemetryEnvelope(jsonLine: String($0))
            }
        }

        @Test func eventsLandInTheirCategoryFilesInOrder() throws {
            let root = try folder()
            let recorder = TelemetryRecorder(root: root, launchID: "20261203-090000-a")
            let task = UUID()
            recorder.record(TelemetryEvent("scheduler", "enqueued", task: task, corr: "c1"))
            recorder.record(TelemetryEvent("runs", "started", task: task, corr: "c1"))
            recorder.record(
                TelemetryEvent(
                    "scheduler",
                    "dispatch_blocked",
                    task: task,
                    corr: "c1",
                    fields: ["why": .string("paused")]
                )
            )
            recorder.record(
                TelemetryEvent("transcripts", "turn", task: task, fields: ["role": .string("user")])
            )
            recorder.record(TelemetryEvent("nonsense", "x"))  // an unknown category is dropped
            recorder.flush()

            let launch = root.appendingPathComponent("20261203-090000-a")
            let scheduler = try records(launch.appendingPathComponent("scheduler.jsonl"))
            #expect(scheduler.map(\.event) == ["enqueued", "dispatch_blocked"])
            #expect(scheduler[1].data["why"] == .string("paused") && scheduler[1].corr == "c1")
            let runs = try records(launch.appendingPathComponent("runs.jsonl"))
            // `mono` orders records across files.
            #expect(scheduler[0].mono < runs[0].mono && runs[0].mono < scheduler[1].mono)
            let transcript = launch.appendingPathComponent("transcripts/\(task.uuidString).jsonl")
            #expect(try records(transcript).count == 1)
            #expect(recorder.dropped == 1)
            let files = try FileManager.default.contentsOfDirectory(atPath: launch.path).sorted()
            #expect(files == ["runs.jsonl", "scheduler.jsonl", "transcripts"])
        }

        @Test func flushAppendsAndIsSafeToRepeat() throws {
            let root = try folder()
            let recorder = TelemetryRecorder(root: root, launchID: "L")
            recorder.record(TelemetryEvent("ui", "a"))
            recorder.flush()
            recorder.flush()
            recorder.record(TelemetryEvent("ui", "b"))
            recorder.flush()
            #expect(try records(root.appendingPathComponent("L/ui.jsonl")).map(\.event) == ["a", "b"])
        }

        // Each file is a ring buffer: past half the cap it rolls to `.1`, so a category never holds
        // much more than its cap and the newest records are always kept.
        @Test func aFullFileRollsOverAndKeepsTheNewest() throws {
            let root = try folder()
            let recorder = TelemetryRecorder(root: root, launchID: "L", maxFileBytes: 2_000)
            for i in 0..<60 {
                recorder.record(TelemetryEvent("tools", "call", fields: ["i": .int(Int64(i))]))
                recorder.flush()
            }
            let current = root.appendingPathComponent("L/tools.jsonl")
            let previous = root.appendingPathComponent("L/tools.jsonl.1")
            let size = { (url: URL) in
                (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            }
            #expect(FileManager.default.fileExists(atPath: previous.path))
            #expect(size(current) + size(previous) <= 2_000 + 300)
            #expect(try records(current).last?.data["i"] == .int(59))
        }

        @Test func onlyTheNewestLaunchesAreKept() throws {
            let root = try folder()
            for id in ["20261201-1", "20261202-1", "20261202-2", "20261203-1"] {
                try FileManager.default.createDirectory(
                    at: root.appendingPathComponent(id),
                    withIntermediateDirectories: true
                )
            }
            try Data().write(to: root.appendingPathComponent("not-a-launch.txt"))
            _ = TelemetryRecorder(root: root, launchID: "20261203-2", keepLaunches: 3)
            let left = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
            #expect(left == ["20261202-2", "20261203-1", "20261203-2", "not-a-launch.txt"])
        }

        @Test func startMakesTheSharedRecorderInANewLaunchFolder() throws {
            let root = try folder()
            let previous = TelemetryRecorder.current
            defer { TelemetryRecorder.current = previous }
            let launch = try #require(DebugTelemetry.start(root: root))
            #expect(launch.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL)
            #expect(TelemetryRecorder.current?.launchFolder == launch)
            DebugTelemetry.record(TelemetryEvent("ui", "launched"))
            DebugTelemetry.flush()
            #expect(try records(launch.appendingPathComponent("ui.jsonl")).map(\.event) == ["launched"])
        }

        @Test func recordsArePrivateToTheUser() throws {
            // They hold prompts and tool data: folders 0700, files 0600.
            let root = try folder()
            let recorder = TelemetryRecorder(root: root, launchID: "20261204-090000-a")
            let task = UUID()
            recorder.record(TelemetryEvent("transcripts", "assistant", task: task))
            recorder.flush()
            func mode(_ url: URL) throws -> Int {
                (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? -1
            }
            #expect(try mode(recorder.launchFolder) == 0o700)
            let file = recorder.launchFolder.appendingPathComponent("transcripts/\(task.uuidString).jsonl")
            #expect(try mode(file.deletingLastPathComponent()) == 0o700)
            #expect(try mode(file) == 0o600)
        }

        @Test func theSharedRecorderIsWhatTheShimWritesTo() throws {
            let root = try folder()
            TelemetryRecorder.current = TelemetryRecorder(root: root, launchID: "L")
            defer { TelemetryRecorder.current = nil }
            DebugTelemetry.record(TelemetryEvent("model", "loaded", fields: ["gb": .double(4.95)]))
            DebugTelemetry.flush()
            #expect(try records(root.appendingPathComponent("L/model.jsonl")).first?.event == "loaded")
        }
    }
#endif

#if MINIONS_DEBUG_TELEMETRY
    // tel-bundle (spec §5): the zip holds every kept launch's files, the extras the app adds, a
    // README and a manifest whose hashes verify.
    struct DebugBundleTests {
        @Test func aBundleZipsLaunchesAndExtrasWithAVerifyingManifest() throws {
            let fm = FileManager.default
            let base = fm.temporaryDirectory.appendingPathComponent("bundle-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: base) }
            let root = base.appendingPathComponent("Telemetry")
            let recorder = TelemetryRecorder(root: root, launchID: "20261204-090000-a")
            let task = UUID()
            recorder.record(TelemetryEvent("runs", "run_started", task: task))
            recorder.record(TelemetryEvent("transcripts", "assistant", task: task))
            recorder.record(TelemetryEvent("runs", "run_ended", task: task))
            recorder.flush()
            let desktop = base.appendingPathComponent("Desktop")
            try fm.createDirectory(at: desktop, withIntermediateDirectories: true)

            let zip = try #require(
                try DebugTelemetry.exportBundle(
                    telemetryRoot: root,
                    extras: ["system.json": Data("{}".utf8), "../escape.txt": Data("x".utf8)],
                    info: DebugBundleInfo(
                        version: "0.1.4",
                        build: "300",
                        gitSHA: "abc1234",
                        macOS: "27",
                        chip: "M3"
                    ),
                    destination: desktop
                )
            )
            #expect(zip.deletingLastPathComponent().standardizedFileURL == desktop.standardizedFileURL)
            #expect(zip.lastPathComponent.hasPrefix("MLX-Minions-debug-"))
            #expect(zip.lastPathComponent.hasSuffix("-300.zip"))

            let out = base.appendingPathComponent("out")
            let ditto = Process()
            ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            ditto.arguments = ["-x", "-k", zip.path, out.path]
            try ditto.run()
            ditto.waitUntilExit()
            let top = try #require(try fm.contentsOfDirectory(atPath: out.path).first)
            let folder = out.appendingPathComponent(top)
            let manifest = try JSONDecoder().decode(
                BundleManifest.self,
                from: Data(contentsOf: folder.appendingPathComponent("manifest.json"))
            )
            #expect(manifest.launches == ["20261204-090000-a"])
            #expect(manifest.app.gitSHA == "abc1234")
            let paths = Set(manifest.files.map(\.path))
            #expect(paths.contains("20261204-090000-a/runs.jsonl"))
            #expect(paths.contains("20261204-090000-a/transcripts/\(task.uuidString).jsonl"))
            #expect(paths.contains("system.json"))
            #expect(paths.contains("README.txt"))
            #expect(!paths.contains { $0.contains("..") })
            #expect(manifest.files.first { $0.path.hasSuffix("runs.jsonl") }?.records == 2)
            let results = manifest.verify { try? Data(contentsOf: folder.appendingPathComponent($0)) }
            #expect(results.values.allSatisfy { $0 == .ok })
            #expect(!manifest.timeRange.start.isEmpty && manifest.timeRange.start <= manifest.timeRange.end)
        }
    }
#endif
