import Darwin
import Foundation
import MinionsCore
import MinionsEngine
import Synchronization
import os

/// llama-engine (D-039): one GGUF model on its own `llama-server`, on 127.0.0.1 at a free port
/// with a per-launch key. The server starts on the model's first generation (after the library
/// has made room for it) and stops when the model is unloaded (idle, evicted, or at quit). A
/// missing binary or a server that doesn't come up fails the generation with the reason, never a
/// switch to another model (ST-009). Generations go through `OpenAIEndpointModel`.
final class LlamaServerModel: LibraryModel, @unchecked Sendable {  // state behind `state` (Mutex)
    let id: String
    let files: LlamaServerPlan.Files
    private let prepare: @Sendable () async throws -> Void
    private let startGate = SingleFlight()
    private let state: Mutex<State>
    private static let log = Logger(subsystem: "com.willdee.minions", category: "llama")

    private struct State {
        var process: Process?
        var endpoint: OpenAIEndpointModel?
        var generating = 0
        var parallel: Int
    }

    /// D-098: the context each slot holds, read at every start (the model's limit).
    private let contextPerSlot: @Sendable () -> Int

    init(
        id: String,
        files: LlamaServerPlan.Files,
        parallel: Int,
        contextPerSlot: @escaping @Sendable () -> Int = { LlamaServerPlan.defaultContextPerSlot },
        prepare: @escaping @Sendable () async throws -> Void
    ) {
        self.id = id
        self.files = files
        self.contextPerSlot = contextPerSlot
        self.prepare = prepare
        state = Mutex(State(parallel: max(1, parallel)))
    }

    var modelName: String { id }
    var generating: Int { state.withLock { $0.generating } }
    var isLoaded: Bool { state.withLock { $0.process?.isRunning == true } }

    /// Takes effect at the next start (llama-server fixes its slots when it starts).
    func setParallel(_ n: Int) { state.withLock { $0.parallel = max(1, n) } }
    /// llama-server keeps its own prompt cache per slot; nothing to set.
    func setPromptCacheBytes(_ bytes: Int) {}

    func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                state.withLock { $0.generating += 1 }
                defer { state.withLock { $0.generating -= 1 } }
                do {
                    if request.messages.contains(where: { !$0.images.isEmpty }), self.files.projector == nil {
                        throw MinionsError.modelUnavailable(
                            "\(self.id) can't see images: its folder has no mmproj (vision projector) file."
                        )
                    }
                    let endpoint = try await self.started()
                    for try await event in endpoint.generate(request) { continuation.yield(event) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func load() async throws { _ = try await started() }

    func unload() async {
        let process = state.withLock { state -> Process? in
            defer {
                state.process = nil
                state.endpoint = nil
            }
            return state.process
        }
        guard let process, process.isRunning else { return }
        Self.log.info("stopping llama-server for \(self.id, privacy: .public)")
        process.terminate()
        // Give it a moment to free the GPU, then make sure.
        for _ in 0..<20 where process.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        LlamaServerLeftovers.forget(process.processIdentifier)
    }

    // MARK: Starting

    private func started() async throws -> OpenAIEndpointModel {
        if let ready = state.withLock({ $0.process?.isRunning == true ? $0.endpoint : nil }) { return ready }
        try await startGate.acquire()
        defer { startGate.release() }
        if let ready = state.withLock({ $0.process?.isRunning == true ? $0.endpoint : nil }) { return ready }
        try await prepare()
        guard let binary = LlamaServerBinary.locate() else {
            throw MinionsError.modelUnavailable(
                "\(id) is a GGUF model and needs llama-server, which isn't in this build (Scripts/build-llama-server.sh)."
            )
        }
        let port = try Self.freePort()
        let key = UUID().uuidString + UUID().uuidString
        let process = Process()
        process.executableURL = binary
        process.arguments = LlamaServerPlan.arguments(
            model: files.model,
            projector: files.projector,
            port: port,
            parallel: state.withLock { $0.parallel },
            contextPerSlot: contextPerSlot()
        )
        process.environment = LlamaServerPlan.environment(apiKey: key)
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        let tail = LogTail()
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { tail.append(data) }
        }
        Self.log.info("starting llama-server for \(self.id, privacy: .public) on port \(port)")
        try process.run()
        LlamaServerLeftovers.remember(process.processIdentifier)
        let endpoint = try OpenAIEndpointModel(
            endpoint: "http://127.0.0.1:\(port)/v1",
            model: id,
            apiKey: key
        )
        state.withLock {
            $0.process = process
            $0.endpoint = endpoint
        }
        do {
            try await Self.waitUntilReady(port: port, key: key, process: process)
        } catch {
            await unload()
            let said = tail.text.split(separator: "\n").suffix(3).joined(separator: " ")
            throw MinionsError.modelUnavailable(
                "llama-server didn't start \(id): \(error.localizedDescription)\(said.isEmpty ? "" : " — \(said)")"
            )
        }
        Self.log.info("llama-server ready for \(self.id, privacy: .public)")
        return endpoint
    }

    /// Polls `/health` until 200 (the model is loaded), the process exits, or 3 minutes pass.
    private static func waitUntilReady(port: Int, key: String, process: Process) async throws {
        let url = URL(string: "http://127.0.0.1:\(port)/health")!
        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            try Task.checkCancellation()
            guard process.isRunning else { throw StartProblem("it stopped while starting") }
            var request = URLRequest(url: url, timeoutInterval: 2)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            if let (_, response) = try? await URLSession.shared.data(for: request),
                (response as? HTTPURLResponse)?.statusCode == 200
            {
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw StartProblem("it wasn't ready within 3 minutes")
    }

    private struct StartProblem: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    /// A port the kernel says is free now (bind to 0, read it back, close).
    static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw StartProblem("no socket for a port") }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound else { throw StartProblem("no free port") }
        return Int(UInt16(bigEndian: address.sin_port))
    }
}

/// The last few KB of a server's stderr, for the message when it fails to start.
private final class LogTail: @unchecked Sendable {  // lock-guarded
    private let lock = NSLock()
    private var data = Data()
    func append(_ more: Data) {
        lock.withLock {
            data.append(more)
            if data.count > 8192 { data = data.suffix(8192) }
        }
    }
    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
}

/// Where the `llama-server` binary is: `MINIONS_LLAMA_SERVER`, else beside the app's (or CLI's)
/// executable, else the repo's build output (development).
enum LlamaServerBinary {
    static func locate(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let path = environment["MINIONS_LLAMA_SERVER"] { candidates.append(URL(fileURLWithPath: path)) }
        if let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            candidates.append(exe.deletingLastPathComponent().appendingPathComponent("llama-server"))
        }
        candidates.append(
            URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent(
                "build.noindex/llama/llama-server"
            )
        )
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }
}

/// Servers this app started, as "pid parent-pid" lines in a small file; at launch any still
/// running whose app has gone (a crash) are stopped. Only processes named `llama-server`, and
/// never one whose app is still running (the Desktop build and a dev build may run side by side).
enum LlamaServerLeftovers {
    private static let lock = NSLock()
    static var file: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("minions-llama-servers.txt")
    }

    static func remember(_ pid: Int32) {
        registerExitHook
        update { $0[pid] = getpid() }
    }

    /// On any normal exit of this process (CLI commands, the app's quit), its servers stop too.
    private static let registerExitHook: Void = {
        atexit { LlamaServerLeftovers.stopMine() }
    }()

    /// Stops the servers this process started (SIGTERM; they free the GPU as they exit).
    static func stopMine() {
        update { entries in
            for (pid, parent) in entries where parent == getpid() {
                if name(of: pid) == "llama-server" { kill(pid, SIGTERM) }
                entries[pid] = nil
            }
        }
    }
    static func forget(_ pid: Int32) { update { $0[pid] = nil } }

    /// Stops servers whose app is gone. Call once at launch, before any model starts.
    static func stopOrphans() {
        update { entries in
            for (pid, parent) in entries where !isAlive(parent) || parent == getpid() {
                if name(of: pid) == "llama-server" {
                    Logger(subsystem: "com.willdee.minions", category: "llama").info(
                        "stopping leftover llama-server \(pid)"
                    )
                    kill(pid, SIGTERM)
                }
                entries[pid] = nil
            }
        }
    }

    private static func update(_ change: (inout [Int32: Int32]) -> Void) {
        lock.withLock {
            var entries = read()
            change(&entries)
            let text = entries.map { "\($0.key) \($0.value)" }.joined(separator: "\n")
            try? text.write(to: file, atomically: true, encoding: .utf8)
        }
    }

    private static func read() -> [Int32: Int32] {
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        var out: [Int32: Int32] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ").compactMap { Int32($0) }
            if parts.count == 2 { out[parts[0]] = parts[1] }
        }
        return out
    }

    private static func isAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    private static func name(of pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let path = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        return URL(fileURLWithPath: path).lastPathComponent
    }
}
