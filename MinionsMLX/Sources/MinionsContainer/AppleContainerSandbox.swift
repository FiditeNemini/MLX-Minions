import Foundation
import MinionsCore
import MinionsEngine
import os

let log = Logger(subsystem: "com.willdee.minions", category: "sandbox")

/// Offline per-task sandboxes on Apple Container, through the `container` CLI (ST-001). One
/// container per task, named `mlx-minions-task-<task id>`, started with networking off, no mounts
/// or volumes, all capabilities dropped, a non-root user and CPU / memory / process limits.
/// Commands run with `container exec` as argument arrays; files go in over exec stdin and come out
/// over exec stdout. If the runtime is missing or stopped, calls fail with
/// `MinionsError.sandboxUnavailable`; nothing ever runs on the host instead.
public struct AppleContainerSandbox: SandboxRuntime {
    /// Time allowed for the CLI's own bookkeeping calls.
    static let controlTimeout: Duration = .seconds(30)
    /// Starting a container boots a small VM: allow for a slow first start.
    static let startTimeout: Duration = .seconds(120)
    /// Downloading the toolchain image (about 24 s on 19 Nov).
    static let pullTimeout: Duration = .seconds(1800)

    public let configuration: AppleContainerConfiguration

    public init(configuration: AppleContainerConfiguration = AppleContainerConfiguration()) {
        self.configuration = configuration
    }

    public var runtimeName: String { "apple-container" }
    public var limits: SandboxLimits { configuration.limits }

    /// The CLI, from a fixed list of absolute paths.
    public static func locateCLI() -> URL? {
        AppleContainerConfiguration.cliSearchPaths.first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    public var isInstalled: Bool { Self.locateCLI() != nil }

    public func availability() async -> SandboxAvailability {
        do { return .available(version: try await requireRunning().version) } catch {
            return .unavailable(reason: (error as? LocalizedError)?.errorDescription ?? "\(error)")
        }
    }

    /// toolsets (D-043): the same sandbox from a built toolset image, required by digest.
    public func create(taskID: UUID, image: SandboxImage?) async throws -> any TaskSandbox {
        guard let image else { return try await create(taskID: taskID) }
        var custom = configuration
        custom.image = image.reference
        custom.imageDigest = image.digest
        return try await AppleContainerSandbox(configuration: custom).create(taskID: taskID)
    }

    public func create(taskID: UUID) async throws -> any TaskSandbox {
        try configuration.validate()
        let (cli, _) = try await requireRunning()
        let name = ContainerArguments.name(for: taskID)
        if try await Self.call(cli, ContainerArguments.inspect(name: name)).status == 0 {
            throw SandboxError.alreadyExists(taskID)
        }
        let sandbox = AppleContainerTaskSandbox(
            taskID: taskID,
            name: name,
            cli: cli,
            configuration: configuration
        )
        try await sandbox.start()
        return sandbox
    }

    public func removeLeftovers(keeping activeTaskIDs: Set<UUID>) async throws -> [String] {
        _ = try await requireRunning()
        var removed = try await Self.removeLeftovers(
            keeping: activeTaskIDs,
            runner: LiveContainerCLI(),
            processID: ProcessInfo.processInfo.processIdentifier,
            isAlive: SearXNGService.processIsAlive
        )
        // The managed SearXNG of a process that is gone (D-033); a live process keeps its own.
        removed += try await SearXNGService.removeLeftovers()
        removed += try await ExitService.removeLeftovers()
        return removed
    }

    /// A task sandbox is a leftover when the process that started it is gone, or is this process
    /// and the task isn't active. One without a valid owner label (made before D-143) is a leftover.
    static func removeLeftovers(
        keeping activeTaskIDs: Set<UUID>,
        runner: any ContainerCommandRunning,
        processID: Int32,
        isAlive: @Sendable (Int32) -> Bool
    ) async throws -> [String] {
        let listed = try await runner.run(ContainerArguments.list, timeout: controlTimeout)
        guard listed.status == 0 else {
            throw SandboxError.runtimeFailed(SandboxOutput.message(listed.stderr))
        }
        var removed: [String] = []
        for (name, owner) in try containers(fromListJSON: listed.stdout) {
            guard let id = ContainerArguments.taskID(fromName: name), !activeTaskIDs.contains(id) else {
                continue
            }
            if let owner, owner != processID, isAlive(owner) {
                log.info("keeping sandbox \(name, privacy: .public): process \(owner) is using it")
                continue
            }
            log.info("removing leftover sandbox \(name, privacy: .public)")
            let deleted = try await runner.run(ContainerArguments.delete(name: name), timeout: controlTimeout)
            let message = SandboxOutput.message(deleted.stderr)
            guard deleted.status == 0 || message.contains("not found") else {
                throw SandboxError.runtimeFailed(message)
            }
            removed.append(name)
        }
        return removed
    }

    /// Container ids from `container list --format json`. Untrusted: bounded and type-checked.
    static func containerNames(fromListJSON data: Data) throws -> [String] {
        try containers(fromListJSON: data).map(\.name)
    }

    /// The same, each with the process id in its owner label; nil when that is missing or invalid.
    static func containers(fromListJSON data: Data) throws -> [(name: String, owner: Int32?)] {
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw SandboxError.runtimeFailed("the container list was not the expected JSON")
        }
        return array.compactMap { row in
            guard let configuration = row["configuration"] as? [String: Any],
                let name = configuration["id"] as? String, name.utf8.count <= 256
            else { return nil }
            let labels = configuration["labels"] as? [String: Any]
            let owner = (labels?[AppleContainerConfiguration.ownerLabel] as? String).flatMap { Int32($0) }
            return (name, owner.flatMap { $0 > 0 ? $0 : nil })
        }
    }

    /// The CLI, its service running, and the pinned image present (pulled by digest if missing,
    /// D-028; the sandbox itself stays offline: the container service does the download).
    private func requireRunning() async throws -> (cli: URL, version: String) {
        guard let cli = Self.locateCLI() else {
            throw MinionsError.sandboxUnavailable(
                "Apple Container isn't installed (looked for \(AppleContainerConfiguration.cliSearchPaths.joined(separator: ", ")))."
            )
        }
        let status = try await Self.call(cli, ContainerArguments.status)
        let json = (try? JSONSerialization.jsonObject(with: status.stdout)) as? [String: Any]
        guard status.status == 0, json?["status"] as? String == "running" else {
            throw MinionsError.sandboxUnavailable(
                "the container service isn't running (start it with `container system start`)."
            )
        }
        let version =
            ((json?["client"] as? [String: Any])?["version"] as? String).map { String($0.prefix(40)) } ?? "?"
        var inspected = try await Self.call(
            cli,
            ContainerArguments.imageInspect(configuration.image),
            stdoutCap: 4 << 20
        )
        // D-028: a missing image named by digest is pulled, by that digest only.
        if inspected.status != 0, let reference = configuration.pullReference {
            log.info("the sandbox image isn't on this Mac; downloading \(reference, privacy: .public) (once)")
            let pulled = try await Self.call(
                cli,
                ContainerArguments.imagePull(reference),
                timeout: Self.pullTimeout
            )
            guard pulled.status == 0, !pulled.timedOut else {
                throw MinionsError.sandboxUnavailable(
                    "couldn't download the sandbox image \(reference): \(pulled.timedOut ? "timed out" : SandboxOutput.message(pulled.stderr))."
                )
            }
            inspected = try await Self.call(
                cli,
                ContainerArguments.imageInspect(configuration.image),
                stdoutCap: 4 << 20
            )
        }
        guard inspected.status == 0 else {
            throw MinionsError.sandboxUnavailable(
                "the sandbox image \(configuration.image) isn't on this Mac; \(configuration.imageMissingHint)."
            )
        }
        // A local tag can be rebuilt under the same name, and a pull must bring exactly the pinned
        // build: only an image with the pinned digest is used.
        if let pinned = configuration.pinnedDigest,
            AppleContainerConfiguration.localDigest(fromInspectJSON: inspected.stdout) != pinned
        {
            throw MinionsError.sandboxUnavailable(
                "the sandbox image \(configuration.image) on this Mac is not the pinned build (\(pinned)); scan the new build and pin its digest (sandbox/README.md)."
            )
        }
        return (cli, version)
    }

    static func call(
        _ cli: URL,
        _ arguments: [String],
        stdin: Data? = nil,
        timeout: Duration = controlTimeout,
        stdoutCap: Int = 1 << 20,
        stderrCap: Int = 64 << 10,
        environment: [String: String] = [:]
    ) async throws -> ProcessOutput {
        try await ProcessRunner.run(
            cli,
            arguments,
            stdin: stdin,
            timeout: timeout,
            stdoutCap: stdoutCap,
            stderrCap: stderrCap,
            environment: environment
        )
    }
}

/// One task's container. Holds no state beyond its name, so it is freely shareable.
struct AppleContainerTaskSandbox: TaskSandbox {
    let taskID: UUID
    let name: String
    let cli: URL
    let configuration: AppleContainerConfiguration

    var limits: SandboxLimits { configuration.limits }
    private var workspace: String { configuration.workspaceRoot }

    func start() async throws {
        log.info("starting sandbox \(name, privacy: .public) (boots a VM; can take a few seconds)")
        let created = try await AppleContainerSandbox.call(
            cli,
            ContainerArguments.create(name: name, configuration),
            timeout: AppleContainerSandbox.startTimeout
        )
        guard created.status == 0, !created.timedOut else {
            try? await Self.remove(name, cli: cli)  // never leave a half-made container behind
            throw SandboxError.runtimeFailed(
                created.timedOut ? "starting the container timed out" : SandboxOutput.message(created.stderr)
            )
        }
        // From /tmp: exec would otherwise create the missing working directory itself, as root.
        let made = try await control(["mkdir", "-p", workspace], in: "/tmp")
        guard made.status == 0 else {
            try? await Self.remove(name, cli: cli)
            throw SandboxError.runtimeFailed(
                "couldn't create the workspace: \(SandboxOutput.message(made.stderr))"
            )
        }
    }

    func run(_ command: SandboxCommand) async throws -> SandboxResult {
        let (timeout, cap) = try command.resolved(under: limits)
        if !command.workingDirectory.isRoot {
            // Made by the sandbox user; exec would otherwise create a missing one as root.
            let made = try await control(["mkdir", "-p", command.workingDirectory.absolute(under: workspace)])
            guard made.status == 0 else {
                throw SandboxError.fileOperationFailed(SandboxOutput.message(made.stderr))
            }
        }
        let out = try await AppleContainerSandbox.call(
            cli,
            ContainerArguments.exec(
                name: name,
                user: configuration.user,
                workingDirectory: command.workingDirectory.absolute(under: workspace),
                argv: command.argv
            ),
            timeout: timeout,
            stdoutCap: cap,
            stderrCap: cap
        )
        let stdout = SandboxOutput.text(out.stdout, cap: cap, totalBytes: out.stdoutBytes)
        let stderr = SandboxOutput.text(out.stderr, cap: cap, totalBytes: out.stderrBytes)
        var result = SandboxResult(
            exitCode: out.timedOut ? nil : out.status,
            stdout: stdout.text,
            stderr: stderr.text,
            stdoutTruncated: stdout.truncated,
            stderrTruncated: stderr.truncated,
            timedOut: out.timedOut,
            duration: min(out.duration, timeout)
        )
        if out.timedOut { result.sandboxReset = try await recoverAfterTimeout() }
        return result
    }

    /// Stops whatever the timed-out command left running (every process of the sandbox user but
    /// PID 1), then checks the container still answers. If it doesn't, it is replaced: returns true.
    private func recoverAfterTimeout() async throws -> Bool {
        log.info("sandbox \(name, privacy: .public): command timed out; stopping its processes")
        _ = try? await control(["kill", "-9", "-1"])
        if let probe = try? await control(["true"]), probe.status == 0 { return false }
        log.notice("sandbox \(name, privacy: .public) didn't answer after a timeout; replacing it")
        try await Self.remove(name, cli: cli)
        try await start()
        return true
    }

    func writeFile(_ path: SandboxPath, contents: Data) async throws {
        guard let parent = path.parent else {
            throw SandboxError.invalidPath("the workspace root is a folder")
        }
        guard contents.count <= limits.fileWriteCap else {
            throw SandboxError.fileTooLarge(path: path.description, limit: limits.fileWriteCap)
        }
        if !parent.isRoot {
            let made = try await control(["mkdir", "-p", parent.absolute(under: workspace)])
            guard made.status == 0 else {
                throw SandboxError.fileOperationFailed(SandboxOutput.message(made.stderr))
            }
        }
        // dd reads stdin and replaces the file; the path is one argv element, never shell text.
        let wrote = try await control(
            ["dd", "of=" + path.absolute(under: workspace), "bs=65536"],
            stdin: contents
        )
        guard wrote.status == 0, !wrote.timedOut else {
            throw SandboxError.fileOperationFailed(SandboxOutput.message(wrote.stderr))
        }
    }

    func readFile(_ path: SandboxPath, maxBytes: Int?) async throws -> Data {
        guard !path.isRoot else { throw SandboxError.invalidPath("the workspace root is a folder") }
        let cap = min(maxBytes ?? limits.fileReadCap, limits.fileReadCap)
        // One byte past the cap tells "exactly at the cap" from "too large" without reading more.
        let read = try await control(
            ["head", "-c", String(cap + 1), path.absolute(under: workspace)],
            stdoutCap: cap + 1
        )
        guard read.status == 0, !read.timedOut else {
            let message = SandboxOutput.message(read.stderr)
            if message.contains("No such file") { throw SandboxError.fileNotFound(path.description) }
            throw SandboxError.fileOperationFailed(message)
        }
        guard read.stdoutBytes <= cap else {
            throw SandboxError.fileTooLarge(path: path.description, limit: cap)
        }
        return read.stdout
    }

    /// One exec per few MiB instead of one or two per file (`BatchFiles`). If a batch fails (no
    /// python3 in a custom image, a path that is a folder), its files are written one by one,
    /// which reports the exact failure.
    func writeFiles(_ files: [SandboxPath: Data]) async throws {
        for (path, data) in files where path.isRoot || data.count > limits.fileWriteCap {
            if path.isRoot { throw SandboxError.invalidPath("the workspace root is a folder") }
            throw SandboxError.fileTooLarge(path: path.description, limit: limits.fileWriteCap)
        }
        for chunk in BatchFiles.chunks(files, budget: limits.fileWriteCap) {
            try Task.checkCancellation()
            let wrote = try await control(
                ["python3", "-c", BatchFiles.writeScript],
                stdin: BatchFiles.writeFrames(chunk)
            )
            if wrote.status != 0 || wrote.timedOut {
                log.notice(
                    "sandbox \(name, privacy: .public): batch write failed (\(SandboxOutput.message(wrote.stderr), privacy: .public)); writing file by file"
                )
                try await SandboxFiles.writeEach(chunk, to: self)
            }
        }
    }

    /// Up to `BatchFiles.readChunkSize` files per exec; a chunk whose output is not exactly what
    /// was asked for is read again file by file.
    func readFiles(_ paths: [SandboxPath], maxBytes: Int?) async throws -> [SandboxPath: Result<
        Data, SandboxError
    >] {
        let cap = min(maxBytes ?? limits.fileReadCap, limits.fileReadCap)
        let size = BatchFiles.readChunkSize(cap: cap)
        var out: [SandboxPath: Result<Data, SandboxError>] = [:]
        for paths in stride(from: 0, to: paths.count, by: size).map({
            Array(paths[$0..<min($0 + size, paths.count)])
        }) {
            try Task.checkCancellation()
            for path in paths where path.isRoot {
                out[path] = .failure(.invalidPath("the workspace root is a folder"))
            }
            let files = paths.filter { !$0.isRoot }
            guard !files.isEmpty else { continue }
            let read = try await control(
                ["python3", "-c", BatchFiles.readScript, String(cap)],
                stdin: BatchFiles.readRequest(files),
                stdoutCap: files.count * (cap + BatchFiles.recordOverhead)
            )
            do {
                guard read.status == 0, !read.timedOut, read.stdoutBytes == read.stdout.count else {
                    throw SandboxError.fileOperationFailed(SandboxOutput.message(read.stderr))
                }
                out.merge(try BatchFiles.decodeRead(read.stdout, paths: files, cap: cap)) { $1 }
            } catch {
                log.notice(
                    "sandbox \(name, privacy: .public): batch read failed (\(error.localizedDescription, privacy: .public)); reading file by file"
                )
                out.merge(try await SandboxFiles.readEach(files, maxBytes: cap, from: self)) { $1 }
            }
        }
        return out
    }

    func listFiles() async throws -> SandboxListing {
        let cap = limits.listCap * (SandboxPath.maxBytes + 3)
        let found = try await control(["find", ".", "-type", "f", "-print0"], stdoutCap: cap)
        guard found.status == 0, !found.timedOut else {
            throw SandboxError.fileOperationFailed(SandboxOutput.message(found.stderr))
        }
        return Self.listing(
            fromFindOutput: found.stdout,
            cap: limits.listCap,
            complete: found.stdoutBytes <= cap
        )
    }

    /// Paths from `find . -print0`. Untrusted: anything that isn't a valid workspace path is
    /// dropped, and the list is cut at `cap`.
    static func listing(fromFindOutput data: Data, cap: Int, complete: Bool) -> SandboxListing {
        var records = data.split(separator: 0, omittingEmptySubsequences: true)
        if !complete, !records.isEmpty { records.removeLast() }  // may be cut mid-name
        var files: [SandboxPath] = []
        for record in records {
            guard let raw = String(data: Data(record), encoding: .utf8), raw.hasPrefix("./"),
                let path = try? SandboxPath(String(raw.dropFirst(2))), !path.isRoot
            else { continue }
            files.append(path)
        }
        files.sort { $0.description < $1.description }
        return SandboxListing(files: Array(files.prefix(cap)), truncated: !complete || files.count > cap)
    }

    func destroy() async throws {
        log.info("removing sandbox \(name, privacy: .public)")
        try await Self.remove(name, cli: cli)
    }

    /// `delete --force` by exact name; already gone counts as removed.
    static func remove(_ name: String, cli: URL) async throws {
        let out = try await AppleContainerSandbox.call(cli, ContainerArguments.delete(name: name))
        let message = SandboxOutput.message(out.stderr)
        guard out.status == 0 || message.contains("not found") else {
            throw SandboxError.runtimeFailed(message)
        }
    }

    /// A trusted helper command in the workspace, as the sandbox user.
    private func control(
        _ argv: [String],
        in directory: String? = nil,
        stdin: Data? = nil,
        stdoutCap: Int = 64 << 10
    ) async throws -> ProcessOutput {
        try await AppleContainerSandbox.call(
            cli,
            ContainerArguments.exec(
                name: name,
                user: configuration.user,
                workingDirectory: directory ?? workspace,
                argv: argv,
                stdin: stdin != nil
            ),
            stdin: stdin,
            stdoutCap: stdoutCap
        )
    }
}
