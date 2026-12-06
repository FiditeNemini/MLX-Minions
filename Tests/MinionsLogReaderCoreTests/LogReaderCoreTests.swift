import Foundation
import MinionsDiagnosticsFormat
import MinionsLogReaderCore
import Testing

// tel-reader (spec §6, D-117, D-121): open a bundle zip safely, verify it, read its records, scan
// for PII and export a redacted copy.
struct LogReaderCoreTests {
    let fm = FileManager.default

    /// A bundle folder like DebugBundle writes, zipped with ditto; returns (zip, base folder).
    func makeBundle(record extra: String = "") throws -> (URL, URL) {
        let base = fm.temporaryDirectory.appendingPathComponent("reader-\(UUID().uuidString)")
        let folder = base.appendingPathComponent("MLX-Minions-debug-20261204-090000-300")
        let task = UUID()
        let lines = [
            TelemetryEnvelope(
                ts: "2026-12-04T09:00:00.000+1300",
                mono: 2,
                cat: .runs,
                event: "run_ended",
                task: task
            ),
            TelemetryEnvelope(
                ts: "2026-12-04T09:00:00.000+1300",
                mono: 1,
                cat: .runs,
                event: "run_started",
                task: task,
                data: ["note": .string("mail alice@example.com" + extra)]
            ),
        ]
        let runs = Data((try lines.map { try $0.jsonLine() }.joined(separator: "\n") + "\n").utf8)
        let files: [String: Data] = ["launch-a/runs.jsonl": runs, "README.txt": Data("not redacted".utf8)]
        for (path, data) in files {
            let url = folder.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        let manifest = BundleManifest(
            app: .init(version: "0.1.4", build: "300", gitSHA: "abc", configuration: "DebugTelemetry"),
            system: .init(macOS: "27", chip: "M3"),
            launches: ["launch-a"],
            timeRange: .init(start: "a", end: "b"),
            files: files.map { BundleManifest.entry(path: $0.key, contents: $0.value) }
        )
        try JSONEncoder().encode(manifest).write(to: folder.appendingPathComponent("manifest.json"))
        let zip = base.appendingPathComponent("bundle.zip")
        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", folder.path, zip.path])
        return (zip, base)
    }

    func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
    }

    @Test func aBundleOpensVerifiesAndReadsItsRecordsInOrder() throws {
        let (zip, base) = try makeBundle()
        defer { try? fm.removeItem(at: base) }
        let bundle = try DebugBundleReader.open(zip)
        defer { bundle.discard() }
        #expect(bundle.manifest.app.build == "300")
        #expect(bundle.integrity.values.allSatisfy { $0 == .ok })
        #expect(bundle.records.map(\.envelope.event) == ["run_started", "run_ended"])
        #expect(bundle.records.first?.file == "launch-a/runs.jsonl")
    }

    @Test func aChangedFileFailsIntegrity() throws {
        let (zip, base) = try makeBundle()
        defer { try? fm.removeItem(at: base) }
        // Tamper inside the source folder and zip again.
        let folder = base.appendingPathComponent("MLX-Minions-debug-20261204-090000-300")
        try Data("changed".utf8).write(to: folder.appendingPathComponent("README.txt"))
        try fm.removeItem(at: zip)
        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", folder.path, zip.path])
        let bundle = try DebugBundleReader.open(zip)
        defer { bundle.discard() }
        #expect(bundle.integrity["README.txt"] == .hashMismatch)
    }

    @Test func aSymlinkInTheBundleIsRefused() throws {
        let (zip, base) = try makeBundle()
        defer { try? fm.removeItem(at: base) }
        let folder = base.appendingPathComponent("MLX-Minions-debug-20261204-090000-300")
        try fm.createSymbolicLink(
            atPath: folder.appendingPathComponent("link").path,
            withDestinationPath: "/etc/hosts"
        )
        try fm.removeItem(at: zip)
        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", folder.path, zip.path])
        #expect(throws: DebugBundleReader.OpenError.self) { try DebugBundleReader.open(zip) }
    }

    @Test func theScanFindsPIIAndTheRedactedCopyHasNoneAndVerifies() throws {
        let (zip, base) = try makeBundle()
        defer { try? fm.removeItem(at: base) }
        let bundle = try DebugBundleReader.open(zip)
        defer { bundle.discard() }
        let scanner = PIIScanner(
            context: .init(homeDirectory: nil, userName: nil, hostNames: [], watchList: [])
        )
        let hits = bundle.scan(scanner)
        #expect(hits.contains { $0.kind == .email && $0.file == "launch-a/runs.jsonl" })

        let out = try bundle.exportRedacted(scanner, to: base)
        let copy = try DebugBundleReader.open(out)
        defer { copy.discard() }
        #expect(copy.manifest.redacted)
        #expect(copy.integrity.values.allSatisfy { $0 == .ok })
        #expect(copy.scan(scanner).filter { $0.kind == .email }.isEmpty)
        #expect(copy.records.count == 2)
    }
}
