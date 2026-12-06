import Foundation

/// D-128 (user 5 Dec: "embedded technical documentation… Perhaps full source code?"): the source
/// and docs of one MLX-Minions commit, read-only, for the diagnosing model to search and read.
/// The whole tree is ~3 MB (~750k tokens), far past a local model's context, so the model reads it
/// on demand. A path is served only if it is one of the snapshot's own files (no `..`, no links
/// followed), and every answer is size-capped.
public struct SourceLibrary: Sendable {
    public struct Hit: Sendable, Equatable {
        public var path: String
        public var line: Int
        public var text: String
    }

    public enum Problem: Error, LocalizedError, Equatable {
        case noSuchFile(String)
        public var errorDescription: String? {
            switch self {
            case .noSuchFile(let path):
                "No file \"\(path)\" in the source snapshot (list_source shows the paths)."
            }
        }
    }

    /// The file the build writes beside the snapshot with its commit (`abc1234` or `abc1234-dirty`).
    public static let commitFile = "SOURCE_COMMIT"
    public static let buildsFile = "BUILD_COMMITS"
    static let extensions: Set<String> = [
        "swift", "md", "sh", "json", "yml", "yaml", "plist", "py", "txt", "metal", "entitlements",
    ]
    static let maxFileBytes = 1_000_000

    public let root: URL
    public let commit: String?
    /// D-130: build number → commit (release build numbers are the commit count), from BUILD_COMMITS.
    public let buildCommits: [String: String]
    /// Relative paths, sorted.
    public let files: [String]
    private let lines: [String: [String]]

    /// Reads every text file under `root`; nil when there is no such folder.
    public init?(root: URL) {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return nil
        }
        let base = root.standardizedFileURL.resolvingSymlinksInPath()
        var found: [String: [String]] = [:]
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let walker = fm.enumerator(at: base, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        while let url = walker?.nextObject() as? URL {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                values.isRegularFile == true, values.isSymbolicLink != true,
                (values.fileSize ?? 0) <= Self.maxFileBytes,
                Self.extensions.contains(url.pathExtension.lowercased())
                    || url.lastPathComponent == "Package.swift",
                let text = try? String(contentsOf: url, encoding: .utf8)
            else { continue }
            let relative = String(url.standardizedFileURL.path.dropFirst(base.path.count + 1))
            found[relative] = text.components(separatedBy: "\n")
        }
        self.root = base
        self.lines = found
        self.files = found.keys.sorted()
        var builds: [String: String] = [:]
        if let text = try? String(contentsOf: base.appendingPathComponent(Self.buildsFile), encoding: .utf8) {
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: " ")
                if parts.count == 2, parts[0].allSatisfy(\.isNumber) {
                    builds[String(parts[0])] = String(parts[1])
                }
            }
        }
        self.buildCommits = builds
        self.commit =
            (try? String(contentsOf: base.appendingPathComponent(Self.commitFile), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Files under `prefix` (a folder such as "Sources/MinionsEngine", or "" for all), at most `limit`.
    public func list(_ prefix: String, limit: Int = 300) -> (paths: [String], total: Int) {
        let clean = Self.clean(prefix)
        let matching = clean.isEmpty ? files : files.filter { $0 == clean || $0.hasPrefix(clean + "/") }
        return (Array(matching.prefix(limit)), matching.count)
    }

    /// Lines containing `text` (case-insensitive), in files under `prefix`.
    public func search(_ text: String, under prefix: String = "", limit: Int = 40) -> (
        hits: [Hit], total: Int
    ) {
        let needle = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return ([], 0) }
        var hits: [Hit] = []
        var total = 0
        for path in list(prefix, limit: .max).paths {
            for (i, line) in (lines[path] ?? []).enumerated()
            where line.range(of: needle, options: .caseInsensitive) != nil {
                total += 1
                if hits.count < limit {
                    hits.append(
                        Hit(
                            path: path,
                            line: i + 1,
                            text: Self.clip(line.trimmingCharacters(in: .whitespaces), 220)
                        )
                    )
                }
            }
        }
        return (hits, total)
    }

    /// Lines `start`… of `path`, numbered, at most `count` (and 300).
    public func read(_ path: String, from start: Int = 1, count: Int = 150) throws(Problem) -> String {
        guard let all = lines[Self.clean(path)] else { throw .noSuchFile(path) }
        let first = max(1, min(start, all.count))
        let last = min(all.count, first + max(1, min(count, 300)) - 1)
        let body = (first...last).map { "\($0)\t\(all[$0 - 1])" }.joined(separator: "\n")
        return "\(Self.clean(path)) lines \(first)-\(last) of \(all.count)\n\(body)"
    }

    static func clean(_ path: String) -> String {
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while p.hasPrefix("./") { p.removeFirst(2) }
        while p.hasPrefix("/") { p.removeFirst() }
        while p.hasSuffix("/") { p.removeLast() }
        return p
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit)) + "…"
    }
}
