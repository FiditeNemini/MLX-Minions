import Foundation
import MinionsCore

// The sandbox contract (ST-001). One disposable, offline Linux sandbox per task. Image, network,
// identity and limits are trusted configuration, never chosen by the model; the model's command
// arrives as an argv array and is never spliced into a shell string. Files move in and out only by
// explicit copy through the runtime: there are no shared folders. Everything a sandbox returns is
// untrusted, so output is capped and paths are validated here, at the boundary.
//
// Agent tools (`run_command`, `write_file`, …) and reviewed apply sit on top of this later.

/// Resource limits and caps for a sandbox. Trusted configuration with conservative defaults.
public struct SandboxLimits: Sendable, Equatable {
    public var cpus: Int
    public var memoryMiB: Int
    /// Most processes the sandbox user may run at once (fork bombs).
    public var processes: Int
    public var defaultTimeout: Duration
    /// A command may ask for less time than this, never more.
    public var maxTimeout: Duration
    /// Bytes kept per output stream; the rest is discarded and the result says so.
    public var outputCap: Int
    public var fileReadCap: Int
    public var fileWriteCap: Int
    /// Most entries `listFiles` returns.
    public var listCap: Int

    public init(
        cpus: Int = 2,
        memoryMiB: Int = 2048,
        processes: Int = 256,
        defaultTimeout: Duration = .seconds(120),
        maxTimeout: Duration = .seconds(600),
        outputCap: Int = 1 << 20,
        fileReadCap: Int = 8 << 20,
        fileWriteCap: Int = 8 << 20,
        listCap: Int = 10_000
    ) {
        self.cpus = cpus
        self.memoryMiB = memoryMiB
        self.processes = processes
        self.defaultTimeout = defaultTimeout
        self.maxTimeout = maxTimeout
        self.outputCap = outputCap
        self.fileReadCap = fileReadCap
        self.fileWriteCap = fileWriteCap
        self.listCap = listCap
    }

    public static let `default` = SandboxLimits()

    /// Every value positive, the default timeout within the maximum.
    public func validate() throws(SandboxError) {
        let counts = [cpus, memoryMiB, processes, outputCap, fileReadCap, fileWriteCap, listCap]
        guard counts.allSatisfy({ $0 > 0 }), defaultTimeout > .zero, defaultTimeout <= maxTimeout else {
            throw .invalidConfiguration(
                "sandbox limits must be positive and the default timeout within the maximum"
            )
        }
    }
}

/// A path inside the sandbox workspace, relative to its root. Absolute paths, `~`, `..`, control
/// characters and over-long paths are refused, so a host path can't be smuggled in and a transfer
/// can't leave the workspace by name. (Inside the sandbox a symlink can still point elsewhere in
/// the sandbox; the container, not this check, is the security boundary.)
public struct SandboxPath: Sendable, Hashable, CustomStringConvertible {
    public static let maxBytes = 1024
    public static let maxComponentBytes = 255
    public static let maxDepth = 64

    public let components: [String]

    /// The workspace root itself.
    public static let root = SandboxPath(checked: [])

    private init(checked components: [String]) { self.components = components }

    /// Validates `raw`: relative, `/`-separated; `.` and empty components are dropped; "" and "."
    /// mean the root.
    public init(_ raw: String) throws(SandboxError) {
        guard raw.utf8.count <= Self.maxBytes else {
            throw .invalidPath("path is longer than \(Self.maxBytes) bytes")
        }
        guard !raw.hasPrefix("/") else {
            throw .invalidPath("absolute paths are not allowed; use a path relative to the workspace")
        }
        guard !raw.hasPrefix("~") else {
            throw .invalidPath("'~' paths are not allowed; use a path relative to the workspace")
        }
        guard !raw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F || $0 == "\\" })
        else {
            throw .invalidPath("control characters and backslashes are not allowed in paths")
        }
        var parts: [String] = []
        for part in raw.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            guard part != ".." else { throw .invalidPath("'..' is not allowed in paths") }
            guard part.utf8.count <= Self.maxComponentBytes else {
                throw .invalidPath("a path component is longer than \(Self.maxComponentBytes) bytes")
            }
            parts.append(String(part))
        }
        guard parts.count <= Self.maxDepth else {
            throw .invalidPath("path is deeper than \(Self.maxDepth) levels")
        }
        self.components = parts
    }

    public var isRoot: Bool { components.isEmpty }

    /// "." for the root, else `a/b/c`.
    public var description: String { isRoot ? "." : components.joined(separator: "/") }

    public var parent: SandboxPath? { isRoot ? nil : SandboxPath(checked: Array(components.dropLast())) }

    /// The path inside the sandbox under `workspaceRoot` (an absolute path chosen by trusted code).
    public func absolute(under workspaceRoot: String) -> String {
        isRoot ? workspaceRoot : workspaceRoot + "/" + components.joined(separator: "/")
    }
}

/// A command for the sandbox: an argv array, never a shell string. Run `["sh", "-c", script]`
/// explicitly if a shell is wanted; it is then the sandbox's shell, not the host's.
public struct SandboxCommand: Sendable, Equatable {
    public static let maxArguments = 4096
    public static let maxArgumentBytes = 256 * 1024

    public var argv: [String]
    public var workingDirectory: SandboxPath
    /// nil: the sandbox's default. Must not exceed the sandbox's maximum.
    public var timeout: Duration?
    /// Bytes kept per output stream; nil or larger than the sandbox's cap: the cap.
    public var outputCap: Int?

    public init(
        argv: [String],
        workingDirectory: SandboxPath = .root,
        timeout: Duration? = nil,
        outputCap: Int? = nil
    ) {
        self.argv = argv
        self.workingDirectory = workingDirectory
        self.timeout = timeout
        self.outputCap = outputCap
    }

    /// The timeout and per-stream cap to use under `limits`, or why the command is refused.
    public func resolved(under limits: SandboxLimits) throws(SandboxError) -> (
        timeout: Duration, outputCap: Int
    ) {
        guard let program = argv.first, !program.isEmpty else {
            throw .invalidCommand("the command is empty")
        }
        guard !program.hasPrefix("-") else { throw .invalidCommand("the program name can't start with '-'") }
        guard argv.count <= Self.maxArguments else {
            throw .invalidCommand("more than \(Self.maxArguments) arguments")
        }
        guard argv.reduce(0, { $0 + $1.utf8.count }) <= Self.maxArgumentBytes else {
            throw .invalidCommand("the arguments are longer than \(Self.maxArgumentBytes) bytes")
        }
        guard !argv.contains(where: { $0.utf8.contains(0) }) else {
            throw .invalidCommand("an argument contains a NUL byte")
        }
        let timeout = timeout ?? limits.defaultTimeout
        guard timeout > .zero, timeout <= limits.maxTimeout else {
            throw .invalidCommand("the timeout must be between 0 and \(limits.maxTimeout)")
        }
        guard (outputCap ?? 1) > 0 else { throw .invalidCommand("the output cap must be positive") }
        return (timeout, min(outputCap ?? limits.outputCap, limits.outputCap))
    }
}

/// What a command did. Output is cut at the cap (flagged); a command past its timeout is stopped
/// and has no exit code.
public struct SandboxResult: Sendable, Equatable {
    /// nil when the command timed out.
    public var exitCode: Int32?
    public var stdout: String
    public var stderr: String
    public var stdoutTruncated: Bool
    public var stderrTruncated: Bool
    public var timedOut: Bool
    /// After a timeout the sandbox could not be recovered and was replaced by a fresh one: files
    /// written earlier are gone.
    public var sandboxReset: Bool
    public var duration: Duration

    public init(
        exitCode: Int32?,
        stdout: String,
        stderr: String,
        stdoutTruncated: Bool = false,
        stderrTruncated: Bool = false,
        timedOut: Bool = false,
        sandboxReset: Bool = false,
        duration: Duration = .zero
    ) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.stdoutTruncated = stdoutTruncated
        self.stderrTruncated = stderrTruncated
        self.timedOut = timedOut
        self.sandboxReset = sandboxReset
        self.duration = duration
    }

    /// Ran to the end with exit code 0.
    public var succeeded: Bool { exitCode == 0 && !timedOut }
}

/// Files in the workspace; `truncated` when there were more than the sandbox's list cap.
public struct SandboxListing: Sendable, Equatable {
    public var files: [SandboxPath]
    public var truncated: Bool

    public init(files: [SandboxPath], truncated: Bool = false) {
        self.files = files
        self.truncated = truncated
    }
}

public enum SandboxAvailability: Sendable, Equatable {
    case available(version: String)
    case unavailable(reason: String)

    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }
}

/// Sandbox failures. An unavailable runtime is `MinionsError.sandboxUnavailable`: nothing ever
/// falls back to running on the host.
public enum SandboxError: Error, Equatable, LocalizedError {
    case invalidConfiguration(String)
    case invalidPath(String)
    case invalidCommand(String)
    case alreadyExists(UUID)
    /// The task's sandbox was destroyed or never created.
    case noSandbox(UUID)
    case fileNotFound(String)
    case fileTooLarge(path: String, limit: Int)
    case fileOperationFailed(String)
    /// The container runtime itself failed; the message is bounded and cleaned.
    case runtimeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let why): "Sandbox configuration: \(why)."
        case .invalidPath(let why): "Invalid sandbox path: \(why)."
        case .invalidCommand(let why): "Invalid sandbox command: \(why)."
        case .alreadyExists(let id): "Task \(id.uuidString) already has a sandbox."
        case .noSandbox(let id): "Task \(id.uuidString) has no sandbox."
        case .fileNotFound(let path): "No file \(path) in the sandbox."
        case .fileTooLarge(let path, let limit): "\(path) is larger than the \(limit)-byte limit."
        case .fileOperationFailed(let why): "Sandbox file operation failed: \(why)"
        case .runtimeFailed(let why): "The sandbox runtime failed: \(why)"
        }
    }
}

/// One task's sandbox. Safe to call concurrently; `destroy` is idempotent.
public protocol TaskSandbox: Sendable {
    var taskID: UUID { get }
    var limits: SandboxLimits { get }
    func run(_ command: SandboxCommand) async throws -> SandboxResult
    /// Creates parent folders; replaces an existing file.
    func writeFile(_ path: SandboxPath, contents: Data) async throws
    /// At most `maxBytes` (capped by `limits.fileReadCap`); a larger file is `fileTooLarge`.
    func readFile(_ path: SandboxPath, maxBytes: Int?) async throws -> Data
    func listFiles() async throws -> SandboxListing
    func destroy() async throws
    /// Many files at once (copying a workspace in), each as `writeFile` would. Throws at the
    /// first that fails; the ones before it may be written. A runtime may do this in one call.
    func writeFiles(_ files: [SandboxPath: Data]) async throws
    /// Many files at once (a harvest), each as `readFile` would: its data, or `fileNotFound`,
    /// `fileTooLarge` or `fileOperationFailed` for that file alone. Throws only when the
    /// sandbox cannot be read at all.
    func readFiles(_ paths: [SandboxPath], maxBytes: Int?) async throws -> [SandboxPath: Result<
        Data, SandboxError
    >]
}

extension TaskSandbox {
    public func writeFiles(_ files: [SandboxPath: Data]) async throws {
        try await SandboxFiles.writeEach(files, to: self)
    }

    public func readFiles(_ paths: [SandboxPath], maxBytes: Int?) async throws -> [SandboxPath: Result<
        Data, SandboxError
    >] {
        try await SandboxFiles.readEach(paths, maxBytes: maxBytes, from: self)
    }
}

/// The one-file-at-a-time forms of the batch calls: the default, and a runtime's fallback.
public enum SandboxFiles {
    public static func writeEach(_ files: [SandboxPath: Data], to sandbox: any TaskSandbox) async throws {
        for path in files.keys.sorted(by: { $0.description < $1.description }) {
            try Task.checkCancellation()
            guard let data = files[path] else { continue }
            try await sandbox.writeFile(path, contents: data)
        }
    }

    public static func readEach(
        _ paths: [SandboxPath],
        maxBytes: Int?,
        from sandbox: any TaskSandbox
    ) async throws -> [SandboxPath: Result<Data, SandboxError>] {
        var out: [SandboxPath: Result<Data, SandboxError>] = [:]
        for path in paths {
            try Task.checkCancellation()
            do {
                out[path] = .success(try await sandbox.readFile(path, maxBytes: maxBytes))
            } catch let error as SandboxError {
                switch error {
                case .fileNotFound, .fileTooLarge, .fileOperationFailed, .invalidPath:
                    out[path] = .failure(error)
                default: throw error
                }
            }
        }
        return out
    }
}

/// A sandbox image other than the runtime's default: a built toolset, by local tag and digest.
public struct SandboxImage: Sendable, Hashable {
    public var reference: String
    public var digest: String

    public init(reference: String, digest: String) {
        self.reference = reference
        self.digest = digest
    }
}

/// Disposable, offline Linux sandboxes (Apple Container in MinionsMLX, in-memory in the stub).
public protocol SandboxRuntime: Sendable {
    /// toolsets (D-043): the task's sandbox from `image` (nil: the default image).
    func create(taskID: UUID, image: SandboxImage?) async throws -> any TaskSandbox
    var runtimeName: String { get }
    var limits: SandboxLimits { get }
    func availability() async -> SandboxAvailability
    /// Fails with `MinionsError.sandboxUnavailable` when the runtime can't run, and
    /// `SandboxError.alreadyExists` when the task has one.
    func create(taskID: UUID) async throws -> any TaskSandbox
    /// Removes this app's sandboxes whose task is not in `activeTaskIDs` (left over by an earlier
    /// run). Returns the runtime's names for what was removed. Never touches anything else, nor a
    /// sandbox that another live process started.
    func removeLeftovers(keeping activeTaskIDs: Set<UUID>) async throws -> [String]
}

extension SandboxRuntime {
    /// A runtime that can't run other images refuses one, never falls back to its default.
    public func create(taskID: UUID, image: SandboxImage?) async throws -> any TaskSandbox {
        guard image == nil else {
            throw MinionsError.sandboxUnavailable("this sandbox runtime can't run toolset images")
        }
        return try await create(taskID: taskID)
    }
}

/// Output bounding shared by every runtime.
public enum SandboxOutput {
    /// The first `cap` bytes of `data` as text (invalid UTF-8 replaced; a scalar cut at the cap
    /// dropped), and whether anything was cut.
    public static func text(_ data: Data, cap: Int, totalBytes: Int? = nil) -> (text: String, truncated: Bool)
    {
        let total = totalBytes ?? data.count
        let kept = data.prefix(max(0, cap))
        let truncated = total > kept.count
        var text = String(decoding: kept, as: UTF8.self)
        if truncated, text.unicodeScalars.last == "\u{FFFD}" { text.unicodeScalars.removeLast() }
        return (text, truncated)
    }

    /// A message from the runtime made safe to show and log: control characters removed, at most
    /// `limit` characters.
    public static func message(_ data: Data, limit: Int = 500) -> String {
        let text = String(decoding: data.prefix(limit * 4), as: UTF8.self)
        let cleaned = String(
            String.UnicodeScalarView(
                text.unicodeScalars.map { $0.value < 0x20 || $0.value == 0x7F ? " " : $0 }
            )
        )
        .trimmingCharacters(in: .whitespaces)
        return cleaned.count > limit ? String(cleaned.prefix(limit)) + "…" : cleaned
    }
}
