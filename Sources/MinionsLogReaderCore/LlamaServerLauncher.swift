import Foundation
import MinionsCore

/// D-131 (user 5 Dec: "filter the available models to gguf only and reuse the llama server"): the
/// reader stays MLX-free, so it runs GGUF models from MLX-Minions' models folder with the
/// llama-server that ships inside MLX-Minions, on 127.0.0.1 only. One server at a time; it is
/// stopped when another model is chosen and when the reader quits.
public actor LlamaServerLauncher {
    public enum Problem: Error, LocalizedError, Equatable {
        case noServer
        case notGGUF
        case exited(Int32)
        case timedOut

        public var errorDescription: String? {
            switch self {
            case .noServer:
                "MLX-Minions' llama-server wasn't found. Install MLX-Minions in Applications (it ships the server)."
            case .notGGUF: "That model isn't a GGUF file."
            case .exited(let code):
                "llama-server stopped while loading the model (exit \(code)). The model may need more memory."
            case .timedOut: "llama-server didn't finish loading the model within 15 minutes."
            }
        }
    }

    public static let shared = LlamaServerLauncher()

    private var process: Process?
    private var running: (file: String, choice: DiagnosisModelChoice)?

    /// `MINIONS_LLAMA_SERVER`, else the copy inside MLX-Minions in /Applications or ~/Applications.
    public static func serverBinary(environment: [String: String] = ProcessInfo.processInfo.environment)
        -> URL?
    {
        var candidates: [String] = []
        if let path = environment["MINIONS_LLAMA_SERVER"], !path.isEmpty { candidates.append(path) }
        for apps in ["/Applications", NSHomeDirectory() + "/Applications"] {
            candidates.append(apps + "/MLX-Minions.app/Contents/MacOS/llama-server")
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    /// The arguments: loopback only, the chat template from the model, all layers on the GPU.
    static func arguments(file: String, port: Int, alias: String, context: Int) -> [String] {
        [
            "-m", file, "--host", "127.0.0.1", "--port", String(port), "--jinja",
            "-c", String(context), "-ngl", "99", "--alias", alias,
        ]
    }

    /// Serves `choice`'s GGUF file (reusing a server already running it) and returns the choice
    /// pointed at that server. `progress` gets an info line before the long load.
    public func serve(
        _ choice: DiagnosisModelChoice,
        progress: @Sendable (String) -> Void = { _ in }
    ) async throws -> DiagnosisModelChoice {
        guard let file = choice.ggufFile else { throw Problem.notGGUF }
        if let running, running.file == file, process?.isRunning == true { return running.choice }
        stop()
        guard let binary = Self.serverBinary() else { throw Problem.noServer }
        let port = Int.random(in: 18_100...18_899)
        let context = choice.contextWindow ?? 65_536
        let task = Process()
        task.executableURL = binary
        task.arguments = Self.arguments(file: file, port: port, alias: choice.model, context: context)
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        progress("Starting llama-server for \(choice.model) on 127.0.0.1:\(port)…")
        try task.run()
        process = task
        let endpoint = URL(string: "http://127.0.0.1:\(port)/v1")!
        let health = URL(string: "http://127.0.0.1:\(port)/health")!
        let deadline = Date().addingTimeInterval(15 * 60)
        while Date() < deadline {
            try Task.checkCancellation()
            guard task.isRunning else {
                process = nil
                throw Problem.exited(task.terminationStatus)
            }
            var request = URLRequest(url: health, timeoutInterval: 2)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            if let (_, response) = try? await URLSession.shared.data(for: request),
                (response as? HTTPURLResponse)?.statusCode == 200
            {
                var served = choice
                served.endpoint = endpoint
                served.contextWindow = context
                running = (file, served)
                return served
            }
            try await Task.sleep(for: .seconds(1))
        }
        stop()
        throw Problem.timedOut
    }

    public func stop() {
        process?.terminate()
        process = nil
        running = nil
    }

    /// For the app's quit path, which can't await.
    public nonisolated func stopNow() {
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            await stop()
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 2)
    }
}
