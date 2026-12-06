import Darwin
import Foundation
import Synchronization

// xcode-acp step 3 (D-110): the running app hosts ACP agents so a model stays loaded between
// editor conversations. An editor launches `minions-mlx acp --app`, which only relays bytes
// to this Unix-domain socket in the app's data folder (owner-only, mode 0600); each connection
// is one ACP agent on the app's own queue, stores and models. Off unless the user turns on
// Settings ▸ Editors.

public final class ACPSocketServer: Sendable {
    /// The longest socket path macOS accepts (sun_path).
    public static let maxPathBytes = 103
    /// The first line a relay may send to pick the agent (not part of ACP; never answered).
    public static let helloMethod = "_minions/hello"

    public enum Failure: Error, LocalizedError, Equatable {
        case pathTooLong(String)
        case inUse(String)
        case system(String)

        public var errorDescription: String? {
            switch self {
            case .pathTooLong(let path): "The editor socket path is too long: \(path)"
            case .inUse(let path): "Another MLX-Minions is already serving editors at \(path)."
            case .system(let what): "The editor socket could not be opened: \(what)."
            }
        }
    }

    /// Where the app serves editors: `acp.sock` in its data folder, or, when that path is too
    /// long for a socket, `~/Library/Caches/MLX-Minions/acp-<hash of the folder>.sock`.
    public static func path(
        in dataDirectory: URL,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    )
        -> String
    {
        let inFolder = dataDirectory.standardizedFileURL.appendingPathComponent("acp.sock").path
        if inFolder.utf8.count <= maxPathBytes { return inFolder }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325  // FNV-1a, stable across launches
        for byte in dataDirectory.standardizedFileURL.path.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3
        }
        let caches = home.appendingPathComponent("Library/Caches/MLX-Minions", isDirectory: true)
        try? FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        return caches.appendingPathComponent("acp-\(String(hash, radix: 16)).sock").path
    }

    let path: String
    let makeAgent: @Sendable (_ agentName: String?, _ send: @escaping @Sendable (String) -> Void) -> ACPAgent
    let log: @Sendable (String) -> Void
    private let listener = Mutex<Int32>(-1)
    private let clients = Mutex<Set<Int32>>([])

    public init(
        path: String,
        log: @escaping @Sendable (String) -> Void = { _ in },
        makeAgent:
            @escaping @Sendable (_ agentName: String?, _ send: @escaping @Sendable (String) -> Void) ->
            ACPAgent
    ) {
        self.path = path
        self.log = log
        self.makeAgent = makeAgent
    }

    public var isRunning: Bool { listener.withLock { $0 } >= 0 }

    /// A `sockaddr_un` for `path`, or nil when it is too long.
    static func address(_ path: String) -> sockaddr_un? {
        guard path.utf8.count <= maxPathBytes else { return nil }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: Array(path.utf8) + [0])
        }
        return address
    }

    /// Opens a connected socket to `path`, or -1.
    public static func connect(to path: String) -> Int32 {
        guard var address = address(path) else { return -1 }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 {
            close(fd)
            return -1
        }
        return fd
    }

    /// Binds and listens; connections are served until `stop()`.
    public func start() throws {
        guard !isRunning else { return }
        guard var address = Self.address(path) else { throw Failure.pathTooLong(path) }
        // A socket file left by a crashed run is removed; a live one means another app serves.
        if FileManager.default.fileExists(atPath: path) {
            let probe = Self.connect(to: path)
            if probe >= 0 {
                close(probe)
                throw Failure.inUse(path)
            }
            unlink(path)
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.system("socket") }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 8) == 0 else {
            close(fd)
            unlink(path)
            throw Failure.system("bind or listen (errno \(errno))")
        }
        listener.withLock { $0 = fd }
        log("editors: listening at \(path)")
        Thread.detachNewThread { [self] in acceptLoop(fd) }
    }

    /// Stops listening, closes every connection and removes the socket file.
    public func stop() {
        let fd = listener.withLock { fd -> Int32 in
            defer { fd = -1 }
            return fd
        }
        guard fd >= 0 else { return }
        close(fd)
        unlink(path)
        for client in clients.withLock({ $0 }) { shutdown(client, SHUT_RDWR) }
        log("editors: stopped")
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            let client = accept(fd, nil, nil)
            guard client >= 0 else {
                if listener.withLock({ $0 }) != fd { return }  // stopped
                continue
            }
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            clients.withLock { _ = $0.insert(client) }
            serve(client)
        }
    }

    /// One connection: a reader thread splits lines into a stream that one task handles in order.
    private func serve(_ client: Int32) {
        let (lines, continuation) = AsyncStream.makeStream(of: String.self)
        Thread.detachNewThread {
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let count = read(client, &chunk, chunk.count)
                guard count > 0 else { break }
                buffer.append(contentsOf: chunk[0..<count])
                while let newline = buffer.firstIndex(of: 0x0A) {
                    continuation.yield(String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self))
                    buffer.removeSubrange(buffer.startIndex...newline)
                }
                // One message can't grow without bound.
                if buffer.count > 4 * 1024 * 1024 { break }
            }
            continuation.finish()
        }
        let writing = Mutex(())
        let send: @Sendable (String) -> Void = { line in
            writing.withLock { _ in
                let bytes = Array((line + "\n").utf8)
                var offset = 0
                while offset < bytes.count {
                    let written = bytes[offset...].withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
                    guard written > 0 else { return }
                    offset += written
                }
            }
        }
        Task { [self] in
            var agent: ACPAgent?
            for await line in lines {
                if agent == nil {
                    var name: String?
                    if let first = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)),
                        first["method"]?.string == Self.helloMethod
                    {
                        name = first["params"]?["agent"]?.string
                        agent = makeAgent(name, send)
                        continue
                    }
                    agent = makeAgent(nil, send)
                }
                await agent?.handle(line: line)
            }
            await agent?.drain()
            clients.withLock { _ = $0.remove(client) }
            close(client)
        }
    }
}
