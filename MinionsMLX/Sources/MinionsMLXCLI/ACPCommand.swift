import ArgumentParser
import Darwin
import Foundation
import MinionsCore
import MinionsEngine
import MinionsMLX
import MinionsPresentation
import MinionsStore
import Synchronization

/// xcode-acp (D-108): run as an Agent Client Protocol agent for an editor such as Xcode, which
/// launches this command and speaks JSON-RPC on stdin/stdout. Trial: read-only on the project
/// folder, no file writes, no commands on the Mac.
struct ACPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "acp",
        abstract: "Be an Agent Client Protocol agent on stdin/stdout (for Xcode and other editors).",
        discussion: """
            In Xcode: add an ACP agent whose executable is this program and whose arguments are \
            `acp` (and, for example, `--model <folder>` or `--agent-model <id>`). Each Xcode session \
            is a task for the agent with the project folder as its read-only workspace; replies, \
            reasoning and tool calls stream into Xcode. Logs go to stderr. Tasks are kept in their \
            own data folder (not the app's), so they can be read with `task` and `monitor`.
            """
    )

    @OptionGroup var generation: GenerationOptions

    @Option(
        help:
            "The data folder for the editor's tasks (default: ~/Library/Application Support/MLX-Minions Xcode)."
    )
    var data: String?

    @Option(help: "The agent that answers (created with Swift and Xcode instructions if it doesn't exist).")
    var agent = ACPCommand.defaultAgent

    @Option(
        help: "The model the agent uses, by its id in the models folder (an MLX model or an external engine)."
    )
    var agentModel: String?

    @Flag(
        help:
            "Relay to the running MLX-Minions app (Settings ▸ Editors on): its models stay loaded and the tasks show in its Tasks page."
    )
    var app = false

    static let defaultAgent = TeamTemplate.xcodeAssistantName

    func run() async throws {
        if app { return try await relay() }
        // stdout carries only ACP messages: keep a private copy of it for them and send everything
        // else that would print (libraries, notes) to stderr.
        let acpOut = dup(STDOUT_FILENO)
        guard acpOut >= 0, dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else {
            throw ValidationError("Could not set up stdout for ACP.")
        }
        let output = FileHandle(fileDescriptor: acpOut, closeOnDealloc: true)
        let writing = Mutex(())
        let send: @Sendable (String) -> Void = { line in
            writing.withLock { _ in try? output.write(contentsOf: Data((line + "\n").utf8)) }
        }

        let base =
            data
            ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MLX-Minions Xcode").path
        // One ACP process per data folder (two queues on one database would run each other's
        // tasks). An editor may start one process per conversation: a second one uses the next
        // free extra-N folder inside the first.
        var folder = base
        var lock: Int32 = -1
        for n in 0...8 {
            let candidate = n == 0 ? base : base + "/extra-\(n)"
            try FileManager.default.createDirectory(atPath: candidate, withIntermediateDirectories: true)
            let fd = open(candidate + "/acp.lock", O_CREAT | O_RDWR, 0o600)
            if fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 {
                folder = candidate
                lock = fd
                break
            }
            if fd >= 0 { close(fd) }
        }
        guard lock >= 0 else {
            throw ValidationError(
                "Nine `minions-mlx acp` processes are using \(base); close some conversations."
            )
        }
        let stores = try TaskConsole.stores(in: folder)
        // D-109: the Xcode & Swift team is there to choose with --agent (for example "Xcode Lead").
        if let team = TeamTemplate.all.first(where: { $0.name == TeamTemplate.xcodeSwift }) {
            for member in team.missing(from: try await stores.agents.agents()) {
                try await stores.agents.saveAgent(member)
            }
        }
        var profile =
            try await stores.agents.agents().first {
                $0.name.caseInsensitiveCompare(agent) == .orderedSame
            }
            ?? TeamTemplate.xcodeAssistant(named: agent)
        profile = TeamTemplate.upgradingStepOneAssistant(profile)
        if let agentModel { profile.model = agentModel }
        try await stores.agents.saveAgent(profile)

        // The model loads while the editor finishes its handshake; the first prompt waits for it.
        let options = generation
        let loading = Task { () throws -> TaskQueue in
            let backend = try await options.backend()
            let engine = MinionsEngine(backend: backend, stores: stores)
            let queue = engine.makeTaskQueue(options: options.loopOptions)
            await queue.start()
            return queue
        }
        let acp = ACPAgent(
            configuration: .init(
                agentName: profile.name,
                grants: ACPAgent.editorGrants,
                version: ACPCommand.version
            ),
            stores: stores,
            queueSource: { try await loading.value },
            send: send,
            log: { TaskConsole.note($0) }
        )
        TaskConsole.note("acp: ready (agent \(profile.name), data \(folder))")
        for try await line in FileHandle.standardInput.bytes.lines {
            await acp.handle(line: line)
        }
        // The editor closed stdin: finish what is running, then stop.
        await acp.drain()
        if let queue = try? await loading.value { await queue.stop() }
        flock(lock, LOCK_UN)
        close(lock)
    }

    /// D-110: copy bytes between the editor and the app's editor socket; the app runs the agent.
    func relay() async throws {
        let path = ACPSocketServer.path(in: MinionsStores.defaultDirectory())
        let socket = ACPSocketServer.connect(to: path)
        guard socket >= 0 else {
            throw ValidationError(
                "MLX-Minions isn't serving editors. Open MLX-Minions and turn on Settings ▸ Editors, or remove --app to run on its own."
            )
        }
        TaskConsole.note("acp: relaying to MLX-Minions (agent \(agent))")
        let hello =
            JSONValue.object([
                "jsonrpc": "2.0", "method": .string(ACPSocketServer.helloMethod),
                "params": ["agent": .string(agent)],
            ]).line() + "\n"
        _ = Array(hello.utf8).withUnsafeBytes { write(socket, $0.baseAddress, $0.count) }
        // Editor → app; when the editor closes stdin, the app sees the end too.
        Thread.detachNewThread {
            Self.pump(from: STDIN_FILENO, to: socket)
            shutdown(socket, SHUT_WR)
        }
        // App → editor, until the app closes the connection.
        await Task.detached { Self.pump(from: socket, to: STDOUT_FILENO) }.value
        close(socket)
    }

    static func pump(from source: Int32, to destination: Int32) {
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = read(source, &chunk, chunk.count)
            guard count > 0 else { return }
            var offset = 0
            while offset < count {
                let written = chunk[offset..<count].withUnsafeBytes {
                    write(destination, $0.baseAddress, $0.count)
                }
                guard written > 0 else { return }
                offset += written
            }
        }
    }

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }
}
