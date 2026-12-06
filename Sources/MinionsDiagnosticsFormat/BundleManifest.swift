import CryptoKit
import Foundation

/// `manifest.json` at the root of a debug bundle (spec §5): what built it, what it covers, and every
/// file's size, SHA-256 and record count, so the Log Reader can verify it before showing anything.
public struct BundleManifest: Codable, Hashable, Sendable {
    public static let currentSchema = 1

    public struct App: Codable, Hashable, Sendable {
        public var version: String
        public var build: String
        public var gitSHA: String
        /// The build configuration, e.g. "Telemetry".
        public var configuration: String
        public init(version: String, build: String, gitSHA: String, configuration: String) {
            self.version = version
            self.build = build
            self.gitSHA = gitSHA
            self.configuration = configuration
        }
    }

    public struct System: Codable, Hashable, Sendable {
        public var macOS: String
        public var chip: String
        public init(macOS: String, chip: String) {
            self.macOS = macOS
            self.chip = chip
        }
    }

    public struct TimeRange: Codable, Hashable, Sendable {
        public var start: String
        public var end: String
        public init(start: String, end: String) {
            self.start = start
            self.end = end
        }
    }

    public struct FileEntry: Codable, Hashable, Sendable {
        public var path: String
        public var bytes: Int
        public var sha256: String
        /// Lines in a JSONL file; 0 for any other file.
        public var records: Int
    }

    public enum Integrity: String, Codable, Sendable {
        case ok
        case hashMismatch
        case missing
        case unsafePath
    }

    public var schemaVersion: Int
    public var app: App
    public var system: System
    public var launches: [String]
    public var timeRange: TimeRange
    public var files: [FileEntry]
    /// True for a copy the Log Reader exported with every PII hit replaced.
    public var redacted: Bool

    public init(
        app: App,
        system: System,
        launches: [String],
        timeRange: TimeRange,
        files: [FileEntry],
        redacted: Bool = false
    ) {
        self.schemaVersion = Self.currentSchema
        self.app = app
        self.system = system
        self.launches = launches
        self.timeRange = timeRange
        self.files = files
        self.redacted = redacted
    }

    /// The entry for a file with these contents.
    public static func entry(path: String, contents: Data) -> FileEntry {
        let hash = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
        let records =
            path.hasSuffix(".jsonl")
            ? contents.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true).count : 0
        return FileEntry(path: path, bytes: contents.count, sha256: hash, records: records)
    }

    /// Checks every listed file: `read` returns its contents, or nil when it isn't in the bundle.
    public func verify(read: (String) -> Data?) -> [String: Integrity] {
        var results: [String: Integrity] = [:]
        for file in files {
            guard BundlePath.isSafe(file.path) else {
                results[file.path] = .unsafePath
                continue
            }
            guard let data = read(file.path) else {
                results[file.path] = .missing
                continue
            }
            results[file.path] = Self.entry(path: file.path, contents: data) == file ? .ok : .hashMismatch
        }
        return results
    }
}

/// Zip-slip protection (spec §6): a bundle entry's path must stay inside the folder it is
/// extracted to. Relative, forward slashes only, no `.`/`..`/empty parts, no `~`, backslash or
/// control characters, and not absurdly deep.
public enum BundlePath {
    public static let maxDepth = 8
    public static let maxLength = 512

    public static func isSafe(_ path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count <= maxLength, !path.hasPrefix("/"), !path.hasPrefix("~") else {
            return false
        }
        guard !path.contains("\\"),
            !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= maxDepth else { return false }
        return parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}
