import Foundation
import MinionsCore

/// What a scripted stub command does. A `duration` past the command's timeout makes it time out.
public struct StubCommandOutcome: Sendable, Equatable {
    public var exitCode: Int32
    public var stdout: Data
    public var stderr: Data
    public var duration: Duration

    public init(exitCode: Int32 = 0, stdout: String = "", stderr: String = "", duration: Duration = .zero) {
        self.init(
            exitCode: exitCode,
            stdout: Data(stdout.utf8),
            stderr: Data(stderr.utf8),
            duration: duration
        )
    }

    public init(exitCode: Int32, stdout: Data, stderr: Data, duration: Duration) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.duration = duration
    }
}

/// In-memory sandboxes that honour the contract: the same limits, caps, path rules and errors,
/// scripted command results and a file tree per task. Nothing runs and nothing touches the disk.
public actor StubSandboxRuntime: SandboxRuntime {
    public typealias Script = @Sendable (SandboxCommand) -> StubCommandOutcome

    public nonisolated let runtimeName = "stub"
    public nonisolated let limits: SandboxLimits
    private let unavailableReason: String?
    private let script: Script
    private var trees: [UUID: [SandboxPath: Data]] = [:]
    private var leftovers: Set<UUID>
    private var failingListings = 0

    /// `unavailableReason` set: the runtime behaves as if the container service were missing.
    /// `leftovers`: sandboxes an earlier run left behind (not usable, only removable).
    public init(
        limits: SandboxLimits = .default,
        unavailableReason: String? = nil,
        leftovers: Set<UUID> = [],
        script: @escaping Script = { command in
            StubCommandOutcome(stdout: "(stub) \(command.argv.joined(separator: " "))\n")
        }
    ) {
        self.limits = limits
        self.unavailableReason = unavailableReason
        self.leftovers = leftovers
        self.script = script
    }

    public func availability() -> SandboxAvailability {
        unavailableReason.map { .unavailable(reason: $0) } ?? .available(version: "stub")
    }

    /// The image each sandbox was made from (nil: the default), for tests.
    public private(set) var images: [UUID: SandboxImage] = [:]

    public func create(taskID: UUID, image: SandboxImage?) throws -> any TaskSandbox {
        let sandbox = try create(taskID: taskID)
        if let image { images[taskID] = image }
        return sandbox
    }

    public func create(taskID: UUID) throws -> any TaskSandbox {
        try requireAvailable()
        try limits.validate()
        guard trees[taskID] == nil, !leftovers.contains(taskID) else {
            throw SandboxError.alreadyExists(taskID)
        }
        trees[taskID] = [:]
        return StubTaskSandbox(taskID: taskID, limits: limits, runtime: self)
    }

    public func removeLeftovers(keeping activeTaskIDs: Set<UUID>) throws -> [String] {
        try requireAvailable()
        let stale = (leftovers.union(trees.keys)).subtracting(activeTaskIDs)
        for id in stale {
            leftovers.remove(id)
            trees[id] = nil
        }
        return stale.map { "stub-task-\($0.uuidString.lowercased())" }.sorted()
    }

    /// Tests: what `rm` in the sandbox would do (scripted commands do not touch the file tree).
    public func removeFile(_ path: SandboxPath, taskID: UUID) {
        trees[taskID]?[path] = nil
    }

    /// Tests: makes the next `count` listings fail, as a sandbox that stopped answering would.
    public func failListings(_ count: Int) { failingListings = count }

    /// Task ids that currently have a sandbox (tests).
    public var liveTaskIDs: Set<UUID> { Set(trees.keys).union(leftovers) }

    private func requireAvailable() throws {
        if let unavailableReason { throw MinionsError.sandboxUnavailable(unavailableReason) }
    }

    private func tree(_ id: UUID) throws -> [SandboxPath: Data] {
        try requireAvailable()
        guard let tree = trees[id] else { throw SandboxError.noSandbox(id) }
        return tree
    }

    fileprivate func run(_ command: SandboxCommand, in id: UUID) throws -> SandboxResult {
        _ = try tree(id)
        let (timeout, cap) = try command.resolved(under: limits)
        let outcome = script(command)
        let out = SandboxOutput.text(outcome.stdout, cap: cap)
        let err = SandboxOutput.text(outcome.stderr, cap: cap)
        let timedOut = outcome.duration > timeout
        return SandboxResult(
            exitCode: timedOut ? nil : outcome.exitCode,
            stdout: out.text,
            stderr: err.text,
            stdoutTruncated: out.truncated,
            stderrTruncated: err.truncated,
            timedOut: timedOut,
            duration: min(outcome.duration, timeout)
        )
    }

    fileprivate func write(_ path: SandboxPath, _ contents: Data, in id: UUID) throws {
        var files = try tree(id)
        guard !path.isRoot else { throw SandboxError.invalidPath("the workspace root is a folder") }
        guard contents.count <= limits.fileWriteCap else {
            throw SandboxError.fileTooLarge(path: path.description, limit: limits.fileWriteCap)
        }
        // A file can't sit where a folder is, or under a file.
        guard !files.keys.contains(where: { $0.components.starts(with: path.components) && $0 != path })
        else {
            throw SandboxError.fileOperationFailed("\(path) is a folder")
        }
        var ancestor = path.parent
        while let folder = ancestor, !folder.isRoot {
            guard files[folder] == nil else { throw SandboxError.fileOperationFailed("\(folder) is a file") }
            ancestor = folder.parent
        }
        files[path] = contents
        trees[id] = files
    }

    fileprivate func read(_ path: SandboxPath, maxBytes: Int?, in id: UUID) throws -> Data {
        let files = try tree(id)
        let cap = min(maxBytes ?? limits.fileReadCap, limits.fileReadCap)
        guard let data = files[path] else { throw SandboxError.fileNotFound(path.description) }
        guard data.count <= cap else { throw SandboxError.fileTooLarge(path: path.description, limit: cap) }
        return data
    }

    fileprivate func list(in id: UUID) throws -> SandboxListing {
        if failingListings > 0 {
            failingListings -= 1
            throw SandboxError.runtimeFailed("the listing failed")
        }
        let files = try tree(id).keys.sorted { $0.description < $1.description }
        return SandboxListing(
            files: Array(files.prefix(limits.listCap)),
            truncated: files.count > limits.listCap
        )
    }

    fileprivate func destroy(_ id: UUID) throws {
        try requireAvailable()
        trees[id] = nil
    }
}

/// One task's in-memory sandbox; state lives in the runtime actor.
struct StubTaskSandbox: TaskSandbox {
    let taskID: UUID
    let limits: SandboxLimits
    let runtime: StubSandboxRuntime

    func run(_ command: SandboxCommand) async throws -> SandboxResult {
        try await runtime.run(command, in: taskID)
    }

    func writeFile(_ path: SandboxPath, contents: Data) async throws {
        try await runtime.write(path, contents, in: taskID)
    }

    func readFile(_ path: SandboxPath, maxBytes: Int?) async throws -> Data {
        try await runtime.read(path, maxBytes: maxBytes, in: taskID)
    }

    func listFiles() async throws -> SandboxListing { try await runtime.list(in: taskID) }

    func destroy() async throws { try await runtime.destroy(taskID) }
}
