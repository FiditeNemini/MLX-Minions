import Foundation
import MinionsDiagnosticsFormat

/// One record read from a bundle, with where it came from (for "jump to record").
public struct BundleRecord: Sendable, Identifiable {
    public var id: String { "\(file):\(line)" }
    public var file: String
    public var line: Int
    public var launch: String
    public var envelope: TelemetryEnvelope
}

/// A PII hit in a bundle file.
public struct BundleHit: Sendable, Hashable {
    public var file: String
    public var line: Int
    public var kind: PIIKind
    public var match: String
}

/// tel-reader (spec §6, D-117): a debug bundle unzipped into a private temp folder, checked and
/// read. Bundles are untrusted input: extraction is by `/usr/bin/ditto` into a fresh folder, then
/// every extracted item must be a regular file or folder at a safe relative path (no symlinks, no
/// `..`), and each file is checked against the manifest's SHA-256.
public struct DebugBundleReader: Sendable {
    public enum OpenError: Error, LocalizedError, Equatable {
        case unzipFailed
        case noBundleFolder
        case unsafeEntry(String)
        case noManifest
        case badManifest(String)

        public var errorDescription: String? {
            switch self {
            case .unzipFailed: "The file couldn't be unzipped. Is it a debug bundle (.zip)?"
            case .noBundleFolder: "The zip doesn't hold a debug bundle folder."
            case .unsafeEntry(let path): "The bundle holds an unsafe entry (\(path)); it wasn't opened."
            case .noManifest: "The bundle has no manifest.json."
            case .badManifest(let why): "The bundle's manifest can't be read: \(why)"
            }
        }
    }

    /// Largest file read into memory; bigger ones are listed but their records aren't loaded.
    public static let maxFileBytes = 64 * 1024 * 1024

    public let folder: URL
    public let work: URL
    public let manifest: BundleManifest
    public let integrity: [String: BundleManifest.Integrity]
    /// Every record of every JSONL file, by launch then `mono` (each launch's clock starts at 0).
    public let records: [BundleRecord]
    /// Files that aren't JSONL records (system.json, settings.json, README.txt, …).
    public let otherFiles: [String]

    public static func open(_ zip: URL) throws -> DebugBundleReader {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("minions-reader-\(UUID().uuidString)")
        try fm.createDirectory(
            at: work,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        do {
            let ditto = Process()
            ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            ditto.arguments = ["-x", "-k", zip.path, work.path]
            ditto.standardError = FileHandle.nullDevice
            try ditto.run()
            ditto.waitUntilExit()
            guard ditto.terminationStatus == 0 else { throw OpenError.unzipFailed }
            let top = try fm.contentsOfDirectory(atPath: work.path).filter { $0 != "__MACOSX" }
            guard top.count == 1, isFolder(work.appendingPathComponent(top[0])) else {
                throw OpenError.noBundleFolder
            }
            let folder = work.appendingPathComponent(top[0], isDirectory: true)
            try checkEntries(folder)
            return try read(folder, work: work)
        } catch {
            try? fm.removeItem(at: work)
            throw error
        }
    }

    /// Removes the extracted copy.
    public func discard() { try? FileManager.default.removeItem(at: work) }

    public func data(_ path: String) -> Data? {
        guard BundlePath.isSafe(path) else { return nil }
        return try? Data(contentsOf: folder.appendingPathComponent(path))
    }

    /// Every PII hit in every listed file, by file and line.
    public func scan(_ scanner: PIIScanner) -> [BundleHit] {
        manifest.files.flatMap { entry -> [BundleHit] in
            guard let data = data(entry.path), data.count <= Self.maxFileBytes else { return [] }
            return scanner.scanLines(String(decoding: data, as: UTF8.self)).map {
                BundleHit(file: entry.path, line: $0.line, kind: $0.kind, match: $0.match)
            }
        }
    }

    /// Writes `<name>-redacted.zip` into `directory`: every listed file with each hit replaced by
    /// a stable placeholder, and a manifest with `redacted: true` and new hashes.
    public func exportRedacted(_ scanner: PIIScanner, to directory: URL) throws -> URL {
        let fm = FileManager.default
        let stage = fm.temporaryDirectory.appendingPathComponent("minions-redact-\(UUID().uuidString)")
        let name = folder.lastPathComponent + "-redacted"
        let out = stage.appendingPathComponent(name, isDirectory: true)
        defer { try? fm.removeItem(at: stage) }
        var redactor = PIIRedactor(scanner: scanner)
        var entries: [BundleManifest.FileEntry] = []
        for entry in manifest.files {
            guard let original = data(entry.path) else { continue }
            let text = String(decoding: original, as: UTF8.self)
            let cleaned = Data(redactor.redact(text).utf8)
            let url = out.appendingPathComponent(entry.path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try cleaned.write(to: url)
            entries.append(BundleManifest.entry(path: entry.path, contents: cleaned))
        }
        var copy = manifest
        copy.files = entries
        copy.redacted = true
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(copy).write(to: out.appendingPathComponent("manifest.json"))
        let zip = directory.appendingPathComponent(name + ".zip")
        try? fm.removeItem(at: zip)
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", "--keepParent", out.path, zip.path]
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        return zip
    }

    // MARK: Opening

    /// Zip-slip and symlink check on what ditto extracted.
    static func checkEntries(_ folder: URL) throws {
        let base = folder.standardizedFileURL.path
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey]
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else {
            throw OpenError.noBundleFolder
        }
        while let url = walker.nextObject() as? URL {
            let path = url.standardizedFileURL.path
            let relative = path.hasPrefix(base + "/") ? String(path.dropFirst(base.count + 1)) : path
            let values = try url.resourceValues(forKeys: Set(keys))
            guard path.hasPrefix(base + "/"), BundlePath.isSafe(relative), values.isSymbolicLink != true,
                values.isRegularFile == true || values.isDirectory == true
            else { throw OpenError.unsafeEntry(relative) }
        }
    }

    static func read(_ folder: URL, work: URL) throws -> DebugBundleReader {
        guard let manifestData = try? Data(contentsOf: folder.appendingPathComponent("manifest.json")) else {
            throw OpenError.noManifest
        }
        let manifest: BundleManifest
        do {
            manifest = try JSONDecoder().decode(BundleManifest.self, from: manifestData)
        } catch {
            throw OpenError.badManifest(String(describing: error).prefix(200).description)
        }
        let integrity = manifest.verify { path in
            BundlePath.isSafe(path) ? try? Data(contentsOf: folder.appendingPathComponent(path)) : nil
        }
        var records: [BundleRecord] = []
        var other: [String] = []
        for entry in manifest.files {
            guard entry.path.hasSuffix(".jsonl"), entry.path.contains("/"), entry.bytes <= maxFileBytes,
                BundlePath.isSafe(entry.path),
                let data = try? Data(contentsOf: folder.appendingPathComponent(entry.path))
            else {
                other.append(entry.path)
                continue
            }
            let launch = String(entry.path.split(separator: "/").first ?? "")
            var line = 0
            for raw in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
                line += 1
                guard !raw.isEmpty,
                    let envelope = try? TelemetryEnvelope(jsonLine: String(decoding: raw, as: UTF8.self))
                else { continue }
                records.append(BundleRecord(file: entry.path, line: line, launch: launch, envelope: envelope))
            }
        }
        records.sort {
            ($0.launch, $0.envelope.mono, $0.file, $0.line) < ($1.launch, $1.envelope.mono, $1.file, $1.line)
        }
        return DebugBundleReader(
            folder: folder,
            work: work,
            manifest: manifest,
            integrity: integrity,
            records: records,
            otherFiles: other.sorted()
        )
    }

    private static func isFolder(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }
}
