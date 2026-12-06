import CryptoKit
import Foundation
import MinionsCore
import Testing

@testable import MinionsEngine

// RT-003: pinned revision, per-file SHA-256, resumable, two mirrors.

private let revision = String(repeating: "a", count: 40)

private func sha(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private let weights = Data((0..<10_000).map { UInt8($0 % 251) })
private let config = Data(#"{"model_type":"qwen3_5"}"#.utf8)

private func manifest(mirrors: [String] = ["https://hf.test/m/resolve/{revision}/{path}"]) -> ModelManifest {
    ModelManifest(
        id: "test-model",
        revision: revision,
        files: [
            .init(path: "config.json", size: Int64(config.count), sha256: sha(config)),
            .init(path: "weights/model.safetensors", size: Int64(weights.count), sha256: sha(weights)),
        ],
        mirrors: mirrors
    )
}

/// Serves files from memory in small chunks and records what it was asked for.
private final class FakeFetcher: RangeFetching, @unchecked Sendable {
    var files: [String: Data]
    var failingHosts: Set<String> = []
    var ignoresRange = false
    /// Ends each body after this many bytes without an error, as a closed connection or a
    /// cancelled URLSession stream does.
    var endsAfter: Int?
    /// Cancels the installing task on its first fetch (the user pressing Pause).
    var cancelsCaller = false
    private let lock = NSLock()
    private var _requests: [(url: String, offset: Int64)] = []
    var requests: [(url: String, offset: Int64)] { lock.withLock { _requests } }

    init(files: [String: Data]) { self.files = files }

    func fetch(_ url: URL, from offset: Int64) async throws -> RangeResponse {
        lock.withLock { _requests.append((url.absoluteString, offset)) }
        if let host = url.host(), failingHosts.contains(host) { throw URLError(.cannotConnectToHost) }
        guard let data = files[url.absoluteString] else { throw URLError(.fileDoesNotExist) }
        let start = ignoresRange ? 0 : Int(offset)
        var body = data[start...]
        if let endsAfter { body = body.prefix(endsAfter) }
        if cancelsCaller, url.path.hasSuffix(".safetensors") { withUnsafeCurrentTask { $0?.cancel() } }
        let chunks = AsyncThrowingStream<Data, Error> { continuation in
            var index = body.startIndex
            while index < body.endIndex {
                let end = min(index + 777, body.endIndex)
                continuation.yield(Data(body[index..<end]))
                index = end
            }
            continuation.finish()
        }
        return RangeResponse(startsAt: Int64(start), chunks: chunks)
    }
}

private func hfURL(_ path: String, host: String = "hf.test") -> String {
    "https://\(host)/m/resolve/\(revision)/\(path)"
}

private func tempRoot() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("store-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func served(host: String = "hf.test") -> [String: Data] {
    [hfURL("config.json", host: host): config, hfURL("weights/model.safetensors", host: host): weights]
}

// MARK: Manifest contract

@Test func manifestValidationRejectsUnsafeInput() throws {
    try manifest().validate()
    var m = manifest()
    m.revision = "main"
    #expect(throws: ModelManifest.Invalid.self) { try m.validate() }
    for path in ["../escape", "/etc/passwd", "a//b", "a/./b", "", "weights/../../x", "back\\slash"] {
        m = manifest()
        m.files[1].path = path
        #expect(throws: ModelManifest.Invalid.self, "\(path)") { try m.validate() }
    }
    m = manifest()
    m.files[1].sha256 = "XYZ"
    #expect(throws: ModelManifest.Invalid.self) { try m.validate() }
    m = manifest()
    m.files[1].size = -1
    #expect(throws: ModelManifest.Invalid.self) { try m.validate() }
    m = manifest()
    m.files.append(m.files[0])
    #expect(throws: ModelManifest.Invalid.self, "duplicate path") { try m.validate() }
    m = manifest()
    m.files.removeFirst()
    #expect(throws: ModelManifest.Invalid.self, "no config.json") { try m.validate() }
    #expect(throws: ModelManifest.Invalid.self, "plain http") {
        try manifest(mirrors: ["http://hf.test/{revision}/{path}"]).validate()
    }
    #expect(throws: ModelManifest.Invalid.self, "no path placeholder") {
        try manifest(mirrors: ["https://hf.test/{revision}/model"]).validate()
    }
    #expect(throws: ModelManifest.Invalid.self, "no mirrors") { try manifest(mirrors: []).validate() }
    m = manifest()
    m.id = "../up"
    #expect(throws: ModelManifest.Invalid.self, "id is a folder name") { try m.validate() }
}

@Test func manifestDecodesWithASizeLimitAndValidates() throws {
    let data = try JSONEncoder().encode(manifest())
    #expect(try ModelManifest.decode(data) == manifest())
    #expect(throws: ModelManifest.Invalid.self) { try ModelManifest.decode(Data(count: 2_000_000)) }
    var bad = manifest()
    bad.revision = "HEAD"
    let badData = try JSONEncoder().encode(bad)
    #expect(throws: ModelManifest.Invalid.self) { try ModelManifest.decode(badData) }
}

@Test func mirrorURLsPinTheRevisionAndEncodePaths() throws {
    let m = manifest(mirrors: ["https://hf.test/o/n/resolve/{revision}/{path}"])
    #expect(
        m.url(mirror: 0, path: "weights/model one.safetensors")?.absoluteString
            == "https://hf.test/o/n/resolve/\(revision)/weights/model%20one.safetensors"
    )
    #expect(ModelManifest.huggingFace(repo: "o/n") == "https://huggingface.co/o/n/resolve/{revision}/{path}")
}

// MARK: Store

@Test func freshInstallDownloadsVerifiesAndMovesIntoPlace() async throws {
    let root = try tempRoot()
    let fetcher = FakeFetcher(files: served())
    let store = ModelStore(root: root, fetcher: fetcher)
    #expect(try store.status(manifest()) == .absent)

    let folder = try await store.install(manifest())

    #expect(folder.path == root.appendingPathComponent("test-model").path)
    #expect(try Data(contentsOf: folder.appendingPathComponent("weights/model.safetensors")) == weights)
    #expect(try store.status(manifest()) == .installed)
    #expect(try store.verify(manifest()).isEmpty)
    #expect(
        !FileManager.default.fileExists(atPath: root.appendingPathComponent(".downloads/test-model").path)
    )
    // The installed folder records what it is, revision included.
    let record = try ModelManifest.decode(
        Data(contentsOf: folder.appendingPathComponent(ModelStore.recordName))
    )
    #expect(record.revision == revision)

    // Installed and verified: nothing is fetched again.
    let before = fetcher.requests.count
    _ = try await store.install(manifest())
    #expect(fetcher.requests.count == before)
}

@Test func interruptedDownloadResumesFromThePartFile() async throws {
    let root = try tempRoot()
    let staging = root.appendingPathComponent(".downloads/test-model/weights")
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    try weights.prefix(4_000).write(to: staging.appendingPathComponent("model.safetensors.part"))
    let fetcher = FakeFetcher(files: served())
    let store = ModelStore(root: root, fetcher: fetcher)
    #expect(try store.status(manifest()) == .partial(bytes: 4_000, of: Int64(config.count + weights.count)))

    let folder = try await store.install(manifest())

    #expect(fetcher.requests.contains { $0.url == hfURL("weights/model.safetensors") && $0.offset == 4_000 })
    #expect(try Data(contentsOf: folder.appendingPathComponent("weights/model.safetensors")) == weights)
}

@Test func aServerThatIgnoresRangesRestartsTheFile() async throws {
    let root = try tempRoot()
    let staging = root.appendingPathComponent(".downloads/test-model/weights")
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    try weights.prefix(4_000).write(to: staging.appendingPathComponent("model.safetensors.part"))
    let fetcher = FakeFetcher(files: served())
    fetcher.ignoresRange = true

    let folder = try await ModelStore(root: root, fetcher: fetcher).install(manifest())

    #expect(try Data(contentsOf: folder.appendingPathComponent("weights/model.safetensors")) == weights)
}

@Test func aFailingMirrorFallsBackToTheNextForTheSameFiles() async throws {
    let root = try tempRoot()
    let fetcher = FakeFetcher(files: served(host: "r2.test"))
    fetcher.failingHosts = ["hf.test"]
    let m = manifest(mirrors: [
        "https://hf.test/m/resolve/{revision}/{path}", "https://r2.test/m/resolve/{revision}/{path}",
    ])

    let folder = try await ModelStore(root: root, fetcher: fetcher).install(m)

    #expect(try Data(contentsOf: folder.appendingPathComponent("config.json")) == config)
    #expect(fetcher.requests.contains { $0.url.hasPrefix("https://r2.test/") })
}

@Test func corruptBytesAreDiscardedAndNeverInstalled() async throws {
    let root = try tempRoot()
    var files = served()
    var tampered = weights
    tampered[5] ^= 0xFF
    files[hfURL("weights/model.safetensors")] = tampered
    let store = ModelStore(root: root, fetcher: FakeFetcher(files: files))

    await #expect(throws: ModelStoreError.verificationFailed(path: "weights/model.safetensors")) {
        _ = try await store.install(manifest())
    }
    #expect(try store.status(manifest()) != .installed)
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("test-model").path))
    // The bad part file is gone, so the next attempt starts clean.
    #expect(
        !FileManager.default.fileExists(
            atPath: root.appendingPathComponent(".downloads/test-model/weights/model.safetensors.part").path
        )
    )
}

@Test func aStreamThatEndsEarlyKeepsThePartFileAndIsNotAHashFailure() async throws {
    let root = try tempRoot()
    let fetcher = FakeFetcher(files: served())
    fetcher.endsAfter = 3_000
    let store = ModelStore(root: root, fetcher: fetcher)

    await #expect(throws: ModelStoreError.self) { _ = try await store.install(manifest()) }
    do {
        _ = try await store.install(manifest())
    } catch let error as ModelStoreError {
        if case .verificationFailed = error { Issue.record("a short download is not a hash mismatch") }
    }
    let part = root.appendingPathComponent(".downloads/test-model/weights/model.safetensors.part")
    #expect(FileManager.default.fileExists(atPath: part.path), "kept so the next attempt resumes")

    fetcher.endsAfter = nil
    let folder = try await store.install(manifest())
    #expect(fetcher.requests.contains { $0.url == hfURL("weights/model.safetensors") && $0.offset > 0 })
    #expect(try Data(contentsOf: folder.appendingPathComponent("weights/model.safetensors")) == weights)
}

@Test func pausingMidFileStopsWithCancellationAndKeepsWhatWasDownloaded() async throws {
    let root = try tempRoot()
    let fetcher = FakeFetcher(files: served())
    fetcher.endsAfter = 3_000
    fetcher.cancelsCaller = true
    let store = ModelStore(root: root, fetcher: fetcher)

    let task = Task { try await store.install(manifest()) }
    await #expect(throws: CancellationError.self) { _ = try await task.value }
    #expect(fetcher.requests.count == 2, "config, then the weights: no other mirror is tried after Pause")
    #expect(
        try store.status(manifest())
            == .partial(bytes: Int64(config.count + 3_000), of: Int64(config.count + weights.count)),
        "the bytes so far are kept for Resume"
    )
}

@Test func verifyFindsTamperedInstalledFiles() async throws {
    let root = try tempRoot()
    let store = ModelStore(root: root, fetcher: FakeFetcher(files: served()))
    let folder = try await store.install(manifest())
    try Data("{}".utf8).write(to: folder.appendingPathComponent("config.json"))
    #expect(try store.verify(manifest()) == ["config.json"])
    #expect(try store.status(manifest()) == .damaged)
}

@Test func manifestForALocalFolderHashesEveryFile() throws {
    let folder = try tempRoot()
    try FileManager.default.createDirectory(
        at: folder.appendingPathComponent("weights"),
        withIntermediateDirectories: true
    )
    try config.write(to: folder.appendingPathComponent("config.json"))
    try weights.write(to: folder.appendingPathComponent("weights/model.safetensors"))
    try Data().write(to: folder.appendingPathComponent(".DS_Store"))

    let m = try ModelStore.manifest(
        for: folder,
        id: "test-model",
        revision: revision,
        mirrors: ["https://hf.test/m/resolve/{revision}/{path}"]
    )

    #expect(m == manifest())
}

@Test func aMatchingFolderIsAdoptedNotDownloadedOrTrashed() async throws {
    let root = try tempRoot()
    let folder = root.appendingPathComponent("test-model")
    try FileManager.default.createDirectory(
        at: folder.appendingPathComponent("weights"),
        withIntermediateDirectories: true
    )
    try config.write(to: folder.appendingPathComponent("config.json"))
    try weights.write(to: folder.appendingPathComponent("weights/model.safetensors"))
    let fetcher = FakeFetcher(files: served())
    let store = ModelStore(root: root, fetcher: fetcher)
    #expect(try store.status(manifest()) == .unrecorded)

    _ = try await store.install(manifest())

    #expect(fetcher.requests.isEmpty)
    #expect(try store.status(manifest()) == .installed)
    #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(ModelStore.recordName).path))
}

@Test func theDefaultModelIsPinnedToTheUsersRepo() throws {
    let m = try ModelManifest.decode(Data(DefaultModel.manifestJSON.utf8))
    #expect(m.id == "Qwen3.5-4B-thinking-mlx-8bit")
    #expect(m.revision == "f7b61433a5b71ce97a2a71b6507dc9a9dc050cdf")
    #expect(m.mirrors.first == ModelManifest.huggingFace(repo: "FiditeNemini/Qwen3.5-4B-thinking-mlx-8bit"))
    #expect(m.files.contains { $0.path == "model.safetensors" && $0.size == 5_136_694_595 })
}
