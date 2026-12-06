import CryptoKit
import Foundation
import MinionsCore
import os

private let log = Logger(subsystem: "com.willdee.mlx-minions", category: "model-store")

/// Bytes of one URL from an offset. `startsAt` is where the bytes really begin: the offset when the
/// server honoured the range, 0 when it sent the whole file.
public struct RangeResponse: Sendable {
    public var startsAt: Int64
    public var chunks: AsyncThrowingStream<Data, Error>

    public init(startsAt: Int64, chunks: AsyncThrowingStream<Data, Error>) {
        self.startsAt = startsAt
        self.chunks = chunks
    }
}

public protocol RangeFetching: Sendable {
    func fetch(_ url: URL, from offset: Int64) async throws -> RangeResponse
}

public enum ModelStatus: Sendable, Equatable {
    case absent
    /// Downloaded so far (verified files plus part files), of the manifest's total.
    case partial(bytes: Int64, of: Int64)
    /// Every file present at its size, for this revision. `verify` re-hashes.
    case installed
    /// Installed, but a file is missing or the wrong size.
    case damaged
    /// Another revision is installed under this id.
    case otherRevision(String)
    /// A folder with this id exists but the store didn't install it (e.g. copied in by hand).
    /// `install` adopts it if every file matches, and otherwise replaces it.
    case unrecorded
}

public enum ModelStoreError: Error, LocalizedError, Equatable {
    case verificationFailed(path: String)
    case unreachable(path: String, reason: String)
    case notEnoughSpace(needed: Int64, free: Int64)

    public var errorDescription: String? {
        switch self {
        case .verificationFailed(let path):
            "\(path) did not match its SHA-256 on any mirror. Nothing was installed; try again later."
        case .unreachable(let path, let reason): "Could not download \(path) from any mirror: \(reason)"
        case .notEnoughSpace(let needed, let free):
            "Not enough disk space: the model needs \(Self.gb(needed)) more and \(Self.gb(free)) is free."
        }
    }

    static func gb(_ bytes: Int64) -> String { String(format: "%.1f GB", Double(bytes) / 1e9) }
}

public struct InstallProgress: Sendable {
    public var path: String
    /// Bytes of all files done so far, of the total.
    public var doneBytes: Int64
    public var totalBytes: Int64
    public var mirror: Int
}

/// Installs models exactly as their manifest says (RT-003). Downloads go to
/// `<root>/.downloads/<id>/`, resume from `.part` files, are hashed file by file, and fall back
/// through the mirrors; the folder moves to `<root>/<id>` only when every file is verified, with
/// the manifest beside it as the record. A model it replaces goes to the Trash. Never switches
/// models: it installs the one asked for or fails.
public struct ModelStore: Sendable {
    public static let recordName = "minions-manifest.json"

    public let root: URL
    public let fetcher: any RangeFetching

    public init(root: URL, fetcher: any RangeFetching = URLSessionRangeFetcher()) {
        self.root = root
        self.fetcher = fetcher
    }

    public func folder(_ manifest: ModelManifest) -> URL { root.appendingPathComponent(manifest.id) }
    func staging(_ manifest: ModelManifest) -> URL {
        root.appendingPathComponent(".downloads").appendingPathComponent(manifest.id)
    }

    // MARK: Status and verification

    public func status(_ manifest: ModelManifest) throws -> ModelStatus {
        try manifest.validate()
        let folder = folder(manifest)
        if let data = try? Data(contentsOf: folder.appendingPathComponent(Self.recordName)) {
            guard let record = try? ModelManifest.decode(data) else { return .damaged }
            if record.revision != manifest.revision { return .otherRevision(record.revision) }
            let intact = manifest.files.allSatisfy { size(folder.appendingPathComponent($0.path)) == $0.size }
            return intact ? .installed : .damaged
        }
        if FileManager.default.fileExists(atPath: folder.path) { return .unrecorded }
        let staging = staging(manifest)
        let bytes = manifest.files.reduce(Int64(0)) { sum, file in
            let done = staging.appendingPathComponent(file.path)
            return sum + (size(done) ?? size(done.appendingPathExtension("part")) ?? 0)
        }
        return bytes > 0 ? .partial(bytes: bytes, of: manifest.totalSize) : .absent
    }

    /// Re-hashes the installed folder; returns the paths that don't match (missing ones included).
    public func verify(_ manifest: ModelManifest) throws -> [String] {
        try manifest.validate()
        let folder = folder(manifest)
        return manifest.files.filter { file in
            (try? Self.sha256(of: folder.appendingPathComponent(file.path))) != file.sha256
        }.map(\.path)
    }

    // MARK: Install

    @discardableResult
    public func install(
        _ manifest: ModelManifest,
        progress: (@Sendable (InstallProgress) -> Void)? = nil
    ) async throws -> URL {
        try manifest.validate()
        let folder = folder(manifest)
        switch try status(manifest) {
        case .installed: return folder
        case .unrecorded where try verify(manifest).isEmpty:
            log.info("adopting \(manifest.id, privacy: .public): every file matches the manifest")
            try JSONEncoder().encode(manifest).write(to: folder.appendingPathComponent(Self.recordName))
            return folder
        default: break
        }

        let staging = staging(manifest)
        let fm = FileManager.default
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        if case .partial(let bytes, _) = try status(manifest) {
            log.info("resuming \(manifest.id, privacy: .public): \(bytes) bytes already downloaded")
        }
        try checkSpace(manifest, staging: staging)

        var done: Int64 = 0
        for file in manifest.files {
            try Task.checkCancellation()
            let destination = staging.appendingPathComponent(file.path)
            try fm.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if size(destination) == file.size, (try? Self.sha256(of: destination)) == file.sha256 {
                done += file.size
                continue
            }
            try? fm.removeItem(at: destination)
            try await download(file, of: manifest, to: destination) { mirror, fileBytes in
                progress?(
                    InstallProgress(
                        path: file.path,
                        doneBytes: done + fileBytes,
                        totalBytes: manifest.totalSize,
                        mirror: mirror
                    )
                )
            }
            done += file.size
        }

        try JSONEncoder().encode(manifest).write(to: staging.appendingPathComponent(Self.recordName))
        if fm.fileExists(atPath: folder.path) {
            log.info("moving the previous \(manifest.id, privacy: .public) to the Trash")
            try fm.trashItem(at: folder, resultingItemURL: nil)
        }
        try fm.moveItem(at: staging, to: folder)
        let downloads = staging.deletingLastPathComponent()
        if (try? fm.contentsOfDirectory(atPath: downloads.path))?.isEmpty == true {
            try? fm.removeItem(at: downloads)
        }
        log.info(
            "installed \(manifest.id, privacy: .public) at revision \(manifest.revision, privacy: .public)"
        )
        return folder
    }

    /// One file, trying each mirror in turn; the bytes must hash to the manifest's SHA-256.
    private func download(
        _ file: ModelManifest.File,
        of manifest: ModelManifest,
        to destination: URL,
        progress: (Int, Int64) -> Void
    ) async throws {
        let part = destination.appendingPathExtension("part")
        var failure = ModelStoreError.unreachable(path: file.path, reason: "no mirror")
        for mirror in manifest.mirrors.indices {
            guard let url = manifest.url(mirror: mirror, path: file.path) else { continue }
            do {
                try await fetch(url, size: file.size, into: part) { progress(mirror, $0) }
                // A cancelled URLSession stream just ends: Pause must not look like a short file.
                try Task.checkCancellation()
            } catch {
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                log.info(
                    "mirror \(mirror) failed for \(file.path, privacy: .public): \(error.localizedDescription)"
                )
                failure = .unreachable(path: file.path, reason: error.localizedDescription)
                continue
            }
            let got = size(part) ?? 0
            if got < file.size {
                // The connection ended early: keep the bytes, the next attempt resumes from them.
                log.info("\(file.path, privacy: .public) from mirror \(mirror) ended early at \(got) bytes")
                failure = .unreachable(path: file.path, reason: "the download ended early")
                continue
            }
            if got == file.size, try Self.sha256(of: part) == file.sha256 {
                try FileManager.default.moveItem(at: part, to: destination)
                return
            }
            log.error("\(file.path, privacy: .public) from mirror \(mirror) failed verification; discarded")
            try? FileManager.default.removeItem(at: part)
            failure = .verificationFailed(path: file.path)
        }
        throw failure
    }

    /// Appends to `part` from where it stops, restarting if the server ignores the range.
    private func fetch(_ url: URL, size expected: Int64, into part: URL, progress: (Int64) -> Void)
        async throws
    {
        let fm = FileManager.default
        var offset = size(part) ?? 0
        if offset >= expected {
            try? fm.removeItem(at: part)
            offset = 0
        }
        if !fm.fileExists(atPath: part.path) { fm.createFile(atPath: part.path, contents: nil) }
        let response = try await fetcher.fetch(url, from: offset)
        let handle = try FileHandle(forWritingTo: part)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(response.startsAt))
        var written = response.startsAt
        for try await chunk in response.chunks {
            try handle.write(contentsOf: chunk)
            written += Int64(chunk.count)
            // A server sending more than the manifest's size is wrong; stop rather than fill the disk.
            if written > expected { break }
            progress(written)
        }
    }

    private func checkSpace(_ manifest: ModelManifest, staging: URL) throws {
        let have: Int64 = if case .partial(let bytes, _) = try status(manifest) { bytes } else { 0 }
        guard
            let free = try? staging.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage
        else { return }
        let needed = manifest.totalSize - have
        // Keep 1 GB spare so the Mac doesn't run out while the model loads.
        if free < needed + (1 << 30) { throw ModelStoreError.notEnoughSpace(needed: needed, free: free) }
    }

    // MARK: Helpers

    private func size(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// A manifest for a local model folder: every regular file except hidden ones and the record,
    /// hashed. This is how a model is published (upload the folder, pin the commit, ship this).
    public static func manifest(for folder: URL, id: String, revision: String, mirrors: [String]) throws
        -> ModelManifest
    {
        let base = folder.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        guard
            let walker = FileManager.default.enumerator(
                at: folder,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            )
        else { throw CocoaError(.fileReadNoSuchFile) }
        var files: [ModelManifest.File] = []
        for case let url as URL in walker {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, url.lastPathComponent != recordName else { continue }
            let path = String(url.standardizedFileURL.resolvingSymlinksInPath().path.dropFirst(base.count))
            files.append(.init(path: path, size: Int64(values.fileSize ?? 0), sha256: try sha256(of: url)))
        }
        let manifest = ModelManifest(
            id: id,
            revision: revision,
            files: files.sorted { $0.path < $1.path },
            mirrors: mirrors
        )
        try manifest.validate()
        return manifest
    }
}
