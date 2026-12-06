import Foundation

/// What a model is, byte for byte (RT-003): a pinned revision, every file with its size and SHA-256,
/// and the mirrors that serve that revision. The store installs exactly this or nothing. Manifests
/// come from outside (a file, a download), so `decode` validates before anything trusts them.
public struct ModelManifest: Codable, Hashable, Sendable {
    public struct File: Codable, Hashable, Sendable {
        /// Relative to the model folder, `/`-separated.
        public var path: String
        public var size: Int64
        /// Lower-case hex.
        public var sha256: String

        public init(path: String, size: Int64, sha256: String) {
            self.path = path
            self.size = size
            self.sha256 = sha256
        }
    }

    /// The installed folder's name under the models root.
    public var id: String
    /// A full 40-hex commit: never a branch or tag, which can move.
    public var revision: String
    public var files: [File]
    /// URL templates with `{revision}` and `{path}`, tried in order (Hugging Face first). Every
    /// mirror must serve the same bytes: hashes decide, not the host.
    public var mirrors: [String]

    public init(id: String, revision: String, files: [File], mirrors: [String]) {
        self.id = id
        self.revision = revision
        self.files = files
        self.mirrors = mirrors
    }

    public var totalSize: Int64 { files.reduce(0) { $0 + $1.size } }

    /// The Hugging Face mirror template for a repo ("owner/name").
    public static func huggingFace(repo: String) -> String {
        "https://huggingface.co/\(repo)/resolve/{revision}/{path}"
    }

    /// The URL of one file on one mirror, path segments percent-encoded.
    public func url(mirror index: Int, path: String) -> URL? {
        guard mirrors.indices.contains(index) else { return nil }
        let encoded = path.split(separator: "/").map {
            $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) ?? String($0)
        }
        return URL(
            string: mirrors[index]
                .replacingOccurrences(of: "{revision}", with: revision)
                .replacingOccurrences(of: "{path}", with: encoded.joined(separator: "/"))
        )
    }

    // MARK: Validation

    public struct Invalid: Error, LocalizedError, Equatable {
        public var reason: String
        public var errorDescription: String? { "Invalid model manifest: \(reason)." }
    }

    static let maxBytes = 1_000_000
    static let maxFiles = 10_000
    static let maxFileSize: Int64 = 64 << 30
    static let maxTotalSize: Int64 = 256 << 30

    /// Decodes an untrusted manifest, with a size limit, and validates it.
    public static func decode(_ data: Data) throws -> ModelManifest {
        guard data.count <= maxBytes else { throw Invalid(reason: "larger than \(maxBytes) bytes") }
        let manifest: ModelManifest
        do {
            manifest = try JSONDecoder().decode(ModelManifest.self, from: data)
        } catch {
            throw Invalid(reason: "not a manifest (\(error.localizedDescription))")
        }
        try manifest.validate()
        return manifest
    }

    public func validate() throws {
        func fail(_ reason: String) -> Invalid { Invalid(reason: reason) }
        let hex = { (s: String, n: Int) in s.count == n && s.allSatisfy { "0123456789abcdef".contains($0) } }
        guard Self.isSafeComponent(id) else { throw fail("id \"\(id)\" is not a plain folder name") }
        guard hex(revision, 40) else {
            throw fail("revision must be a full 40-hex commit, not \"\(revision)\"")
        }
        guard !files.isEmpty, files.count <= Self.maxFiles else {
            throw fail("needs 1–\(Self.maxFiles) files")
        }
        var seen = Set<String>()
        for file in files {
            let parts = file.path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard !file.path.isEmpty, parts.allSatisfy(Self.isSafeComponent) else {
                throw fail("unsafe path \"\(file.path)\"")
            }
            guard seen.insert(file.path).inserted else { throw fail("\(file.path) is listed twice") }
            guard hex(file.sha256, 64) else { throw fail("\(file.path) has no lower-case SHA-256") }
            guard (0...Self.maxFileSize).contains(file.size) else {
                throw fail("\(file.path) has an impossible size")
            }
        }
        guard seen.contains("config.json") else { throw fail("no config.json") }
        guard totalSize <= Self.maxTotalSize else { throw fail("larger than 256 GB in all") }
        guard !mirrors.isEmpty else { throw fail("no mirrors") }
        for mirror in mirrors {
            guard mirror.hasPrefix("https://"), mirror.contains("{path}"), mirror.contains("{revision}"),
                URL(
                    string: mirror.replacingOccurrences(of: "{", with: "").replacingOccurrences(
                        of: "}",
                        with: ""
                    )
                )?
                .host() != nil
            else { throw fail("mirror \"\(mirror)\" must be https with {revision} and {path}") }
        }
    }

    /// A single path component that can't climb out of, or hide in, the model folder.
    static func isSafeComponent(_ s: String) -> Bool {
        !s.isEmpty && s != "." && s != ".." && !s.hasPrefix(".") && !s.contains("/") && !s.contains("\\")
            && !s.contains("\0") && s.count <= 255
    }
}
