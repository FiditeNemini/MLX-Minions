import ArgumentParser
import CryptoKit
import Foundation
import MinionsCore
import MinionsEngine

/// The model store (RT-003) from the command line: make a pinned manifest, then status, install
/// (resumable, verified) and verify against it.
struct Model: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Model store: manifest, status, install, verify.",
        subcommands: [MakeManifest.self, Status.self, Install.self, Verify.self]
    )

    struct Store: ParsableArguments {
        @Option(help: "The manifest (JSON) describing the model (default: the app's default model).")
        var manifest: String?

        @Option(help: "Models folder (default: $MINIONS_MODELS or ./models).")
        var root: String?

        func load() throws -> (ModelStore, ModelManifest) {
            let root = root ?? ProcessInfo.processInfo.environment["MINIONS_MODELS"] ?? "models"
            let model =
                try manifest.map { try ModelManifest.decode(Data(contentsOf: URL(fileURLWithPath: $0))) }
                ?? DefaultModel.manifest
            return (ModelStore(root: URL(fileURLWithPath: root)), model)
        }
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show whether the model is installed.")
        @OptionGroup var store: Store

        func run() throws {
            let (store, manifest) = try store.load()
            let status = try store.status(manifest)
            let text =
                switch status {
                case .absent: "not installed"
                case .partial(let bytes, let total): "partly downloaded: \(gb(bytes)) of \(gb(total))"
                case .installed: "installed at \(store.folder(manifest).path)"
                case .damaged: "damaged: a file is missing or the wrong size (install repairs it)"
                case .unrecorded:
                    "a folder with this name exists but wasn't installed by the store (install adopts it if it matches)"
                case .otherRevision(let other):
                    "revision \(other.prefix(12)) installed; manifest pins \(manifest.revision.prefix(12))"
                }
            print("\(manifest.id) @ \(manifest.revision.prefix(12)): \(text)")
        }
    }

    struct Install: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Download, verify and install the model. Interrupted downloads resume."
        )
        @OptionGroup var store: Store

        func run() async throws {
            let (store, manifest) = try store.load()
            note(
                "installing \(manifest.id) @ \(manifest.revision.prefix(12)): \(manifest.files.count) files, \(gb(manifest.totalSize))"
            )
            let started = Date()
            let reporter = ProgressReporter()
            let folder = try await store.install(manifest) { reporter.report($0) }
            note(
                String(
                    format: "installed and verified in %.0fs: %@",
                    Date().timeIntervalSince(started),
                    folder.path
                )
            )
        }
    }

    struct Verify: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Re-hash every installed file against the manifest."
        )
        @OptionGroup var store: Store

        func run() throws {
            let (store, manifest) = try store.load()
            note("hashing \(gb(manifest.totalSize))")
            let bad = try store.verify(manifest)
            guard bad.isEmpty else {
                throw ValidationError("\(bad.count) file(s) do not match: \(bad.joined(separator: ", "))")
            }
            print("\(manifest.id): all \(manifest.files.count) files match")
        }
    }

    struct MakeManifest: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "manifest",
            abstract:
                "Write a pinned manifest for a Hugging Face repo, or for a local folder you have uploaded.",
            discussion: """
                From the Hub: --hf-repo owner/name [--revision main]. The branch is resolved to its \
                commit; LFS files carry their SHA-256, small files are downloaded and hashed.
                From a folder: --folder path --hf-repo owner/name --revision <40-hex commit>.
                """
        )

        @Option(help: "Hugging Face repo (owner/name): the first mirror.")
        var hfRepo: String

        @Option(help: "Branch or commit (from a folder: the 40-hex commit you uploaded).")
        var revision = "main"

        @Option(help: "Hash this local folder instead of reading the Hub.")
        var folder: String?

        @Option(help: "Installed folder name (default: the repo name).")
        var id: String?

        @Option(help: "Further https mirror templates with {revision} and {path}.")
        var mirror: [String] = []

        @Option(name: .shortAndLong, help: "Write here instead of stdout.")
        var output: String?

        func run() async throws {
            let id = id ?? String(hfRepo.split(separator: "/").last ?? "")
            let mirrors = [ModelManifest.huggingFace(repo: hfRepo)] + mirror
            let manifest =
                if let folder {
                    try ModelStore.manifest(
                        for: URL(fileURLWithPath: folder),
                        id: id,
                        revision: revision,
                        mirrors: mirrors
                    )
                } else {
                    try await HubManifest(repo: hfRepo).build(id: id, revision: revision, mirrors: mirrors)
                }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(manifest)
            if let output {
                try data.write(to: URL(fileURLWithPath: output))
                note(
                    "\(manifest.files.count) files, \(gb(manifest.totalSize)) at \(manifest.revision) → \(output)"
                )
            } else {
                print(String(decoding: data, as: UTF8.self))
            }
        }
    }
}

/// Reads a repo's file tree from the Hugging Face API. The API's answers are untrusted input:
/// decoded into fixed shapes with size limits, and the result is validated as a manifest.
struct HubManifest {
    var repo: String

    private struct Info: Decodable { var sha: String }
    private struct Entry: Decodable {
        struct LFS: Decodable {
            var oid: String
            var size: Int64
        }
        var type: String
        var path: String
        var size: Int64?
        var lfs: LFS?
    }

    func build(id: String, revision: String, mirrors: [String]) async throws -> ModelManifest {
        let parts = repo.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2,
            parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }),
            repo.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_./".contains($0)) }),
            revision.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) })
        else { throw ValidationError("--hf-repo must be owner/name and --revision a branch, tag or commit") }
        let commit = try await get(
            Info.self,
            "https://huggingface.co/api/models/\(repo)/revision/\(revision)"
        ).sha
        let tree = try await get(
            [Entry].self,
            "https://huggingface.co/api/models/\(repo)/tree/\(commit)?recursive=true"
        )
        var files: [ModelManifest.File] = []
        for entry in tree
        where entry.type == "file" && !entry.path.split(separator: "/").contains(where: { $0.hasPrefix(".") })
        {
            if let lfs = entry.lfs {
                files.append(.init(path: entry.path, size: lfs.size, sha256: lfs.oid))
            } else {
                // Small git files carry only a SHA-1 in the API: fetch and hash them.
                let url = ModelManifest(id: id, revision: commit, files: [], mirrors: mirrors).url(
                    mirror: 0,
                    path: entry.path
                )!
                let data = try await download(url, limit: 50 << 20)
                let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                files.append(.init(path: entry.path, size: Int64(data.count), sha256: sha))
            }
        }
        let manifest = ModelManifest(
            id: id,
            revision: commit,
            files: files.sorted { $0.path < $1.path },
            mirrors: mirrors
        )
        try manifest.validate()
        return manifest
    }

    private func get<T: Decodable>(_ type: T.Type, _ address: String) async throws -> T {
        guard let url = URL(string: address) else { throw ValidationError("bad URL \(address)") }
        return try JSONDecoder().decode(T.self, from: try await download(url, limit: 10 << 20))
    }

    private func download(_ url: URL, limit: Int) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw ValidationError(
                "\(url.absoluteString) answered HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)"
            )
        }
        guard data.count <= limit else {
            throw ValidationError("\(url.absoluteString) is larger than expected")
        }
        return data
    }
}

/// Prints progress to stderr every 5%, not on every chunk.
private final class ProgressReporter: @unchecked Sendable {
    private let lock = NSLock()
    private var lastStep = -1

    func report(_ p: InstallProgress) {
        let step = p.totalBytes > 0 ? Int(p.doneBytes * 20 / p.totalBytes) : 0
        let changed = lock.withLock {
            defer { lastStep = max(lastStep, step) }
            return step > lastStep
        }
        if changed {
            note(
                "\(step * 5)% (\(gb(p.doneBytes)) of \(gb(p.totalBytes))) \(p.path)\(p.mirror > 0 ? " [mirror \(p.mirror)]" : "")"
            )
        }
    }
}

private func gb(_ bytes: Int64) -> String { String(format: "%.2f GB", Double(bytes) / 1e9) }

private func note(_ text: String) {
    FileHandle.standardError.write(Data("\(text)\n".utf8))
}
