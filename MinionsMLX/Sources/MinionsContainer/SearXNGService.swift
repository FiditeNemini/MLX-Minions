import Foundation
import MinionsEngine
import Security

// D-033 (user, 19 Nov), brief docs/dev/phase5-web.md §5b step 3: the app runs its own SearXNG
// (the published `mlx-minions-searxng` image) as the D-031 search provider. One container per
// process, started on the first search, named `mlx-minions-searxng-<pid>`, its port published on
// 127.0.0.1 only (a fresh port each start), with a fresh `SEARXNG_SECRET` each start (never baked
// into the image). It is a host-side service, not a sandbox: it has the network it needs to
// search, and the app calls it directly at that loopback origin; the model never sees the address.
// Stopped when web access is switched off or the process ends; launch recovery removes the
// leftovers of processes that are gone. Nothing else is ever touched (not task sandboxes, not the
// Tauri app's `minions-svc-*`).

/// Runs the `container` CLI with an argument array. A seam so the service is tested on a stub.
protocol ContainerCommandRunning: Sendable {
    func run(_ arguments: [String], timeout: Duration) async throws -> ProcessOutput
    /// With extra environment for the CLI process: how a secret reaches `--env NAME` without
    /// appearing in any argument list (D-054). Stubs may ignore it.
    func run(_ arguments: [String], timeout: Duration, environment: [String: String]) async throws
        -> ProcessOutput
}

extension ContainerCommandRunning {
    func run(_ arguments: [String], timeout: Duration, environment: [String: String]) async throws
        -> ProcessOutput
    {
        try await run(arguments, timeout: timeout)
    }
}

/// The real CLI, from the fixed list of absolute paths.
struct LiveContainerCLI: ContainerCommandRunning {
    func run(_ arguments: [String], timeout: Duration) async throws -> ProcessOutput {
        try await run(arguments, timeout: timeout, environment: [:])
    }

    func run(_ arguments: [String], timeout: Duration, environment: [String: String]) async throws
        -> ProcessOutput
    {
        guard let cli = AppleContainerSandbox.locateCLI() else {
            throw WebError.unavailable("Apple Container isn't installed, so this container service can't run")
        }
        return try await AppleContainerSandbox.call(
            cli,
            arguments,
            timeout: timeout,
            stdoutCap: 8 << 20,
            environment: environment
        )
    }
}

/// Trusted configuration for the managed SearXNG. Nothing here comes from the model.
public struct SearXNGConfiguration: Sendable, Equatable {
    public static let namePrefix = "mlx-minions-searxng-"
    /// Published 19 Nov (searxng/README.md): upstream 2026.11.18-b867c56a5 plus our settings.yml.
    public static let defaultRepository = "docker.io/fiditenemininet/mlx-minions-searxng"
    public static let defaultImageDigest =
        "sha256:1077e9cf6a70901fdf9bf15399ffaaf61a5fb7d5ea95b9fd6422aaa80e34ffd2"
    public static let defaultImage = defaultRepository + "@" + defaultImageDigest
    /// The port SearXNG listens on inside the container (`server.bind_address` in settings.yml).
    public static let containerPort = 8080

    /// Pinned by digest (`name@sha256:…`): pulled by that digest only, checked after.
    public var image: String
    public var cpus: Int
    public var memoryMiB: Int

    public init(image: String = Self.defaultImage, cpus: Int = 2, memoryMiB: Int = 1024) {
        self.image = image
        self.cpus = cpus
        self.memoryMiB = memoryMiB
    }

    var digest: String? {
        let parts = image.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[0].hasPrefix("-"),
            AppleContainerConfiguration.isDigest(String(parts[1]))
        else { return nil }
        return String(parts[1])
    }

    public func validate() throws(SandboxError) {
        guard digest != nil, !image.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F })
        else { throw .invalidConfiguration("the SearXNG image must be pinned by digest (name@sha256:…)") }
        guard (1...16).contains(cpus), (256...16_384).contains(memoryMiB) else {
            throw .invalidConfiguration("the SearXNG limits are out of range")
        }
    }
}

/// The `container` CLI argument arrays for the managed SearXNG: pure, so they are unit tested.
enum SearXNGArguments {
    static func name(processID: Int32) -> String { SearXNGConfiguration.namePrefix + String(processID) }

    /// The process id in one of our names, or nil for anything that isn't exactly ours.
    static func processID(fromName name: String) -> Int32? {
        guard name.hasPrefix(SearXNGConfiguration.namePrefix) else { return nil }
        let digits = name.dropFirst(SearXNGConfiguration.namePrefix.count)
        guard !digits.isEmpty, digits.count <= 10, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber)
        else { return nil }
        return Int32(digits)
    }

    /// Detached, one port published on 127.0.0.1 only, all capabilities dropped, no mounts. The
    /// secret is a fixed-format value we generate (hex); `container inspect` shows it to this Mac's
    /// user, which is acceptable for a loopback-only instance with no accounts.
    static func run(name: String, port: UInt16, secret: String, _ c: SearXNGConfiguration) -> [String] {
        [
            "run", "--detach", "--progress", "none",
            "--name", name,
            "--publish", "127.0.0.1:\(port):\(SearXNGConfiguration.containerPort)",
            "--cap-drop", "ALL",
            "--cpus", String(c.cpus),
            "--memory", "\(c.memoryMiB)M",
            "--env", "SEARXNG_SECRET=\(secret)",
            c.image,
        ]
    }
}

/// The app-managed SearXNG for this process. `origin()` starts it on demand (concurrent callers
/// share one start) and checks it still answers before handing out its address; a dead instance is
/// replaced. `stop()` deletes it.
public actor SearXNGService {
    static let controlTimeout: Duration = .seconds(30)
    static let startTimeout: Duration = .seconds(120)
    static let pullTimeout: Duration = .seconds(1800)

    public let configuration: SearXNGConfiguration
    private let runner: any ContainerCommandRunning
    private let name: String
    private let pickPort: @Sendable () throws -> UInt16
    private let isHealthy: @Sendable (URL) async -> Bool
    private let readyTimeout: Duration
    private let pollInterval: Duration

    private var running: URL?
    private var starting: Task<URL, any Error>?

    public init(configuration: SearXNGConfiguration = SearXNGConfiguration()) {
        self.init(configuration: configuration, runner: LiveContainerCLI())
    }

    init(
        configuration: SearXNGConfiguration = SearXNGConfiguration(),
        runner: any ContainerCommandRunning,
        processID: Int32 = ProcessInfo.processInfo.processIdentifier,
        pickPort: @escaping @Sendable () throws -> UInt16 = SearXNGService.freeLoopbackPort,
        isHealthy: @escaping @Sendable (URL) async -> Bool = SearXNGService.answersHealthz,
        readyTimeout: Duration = .seconds(60),
        pollInterval: Duration = .milliseconds(250)
    ) {
        self.configuration = configuration
        self.runner = runner
        self.name = SearXNGArguments.name(processID: processID)
        self.pickPort = pickPort
        self.isHealthy = isHealthy
        self.readyTimeout = readyTimeout
        self.pollInterval = pollInterval
    }

    public var isRunning: Bool { running != nil }
    public var containerName: String { name }

    /// The loopback origin of a running, answering instance; starts one if needed.
    public func origin() async throws -> URL {
        if let running {
            if await isHealthy(running) { return running }
            log.info("managed SearXNG stopped answering; replacing it")
            self.running = nil
            await delete()
        }
        if let starting { return try await starting.value }
        let task = Task { try await self.start() }
        starting = task
        defer { starting = nil }
        let url = try await task.value
        running = url
        return url
    }

    /// Deletes our container if one was started. Safe to call any number of times.
    public func stop() async {
        if let starting {
            starting.cancel()
            _ = try? await starting.value
        }
        guard running != nil else { return }
        running = nil
        log.info("stopping the managed SearXNG")
        await delete()
    }

    private func start() async throws -> URL {
        do { try configuration.validate() } catch { throw WebError.unavailable(error.localizedDescription) }
        try await requireImage()
        let port = try pickPort()
        let origin = URL(string: "http://127.0.0.1:\(port)")!
        log.info("starting the managed SearXNG on 127.0.0.1:\(port) (boots a VM; a few seconds)")
        let created = try await runner.run(
            SearXNGArguments.run(name: name, port: port, secret: Self.makeSecret(), configuration),
            timeout: Self.startTimeout
        )
        guard created.status == 0, !created.timedOut else {
            await delete()
            throw WebError.unavailable(
                "the managed SearXNG didn't start: \(created.timedOut ? "timed out" : SandboxOutput.message(created.stderr))"
            )
        }
        let clock = ContinuousClock()
        let deadline = clock.now + readyTimeout
        while clock.now < deadline {
            if Task.isCancelled { break }
            if await isHealthy(origin) {
                log.info("managed SearXNG ready")
                return origin
            }
            try? await Task.sleep(for: pollInterval)
        }
        await delete()
        throw WebError.unavailable("the managed SearXNG didn't become ready in time")
    }

    private func delete() async {
        _ = try? await runner.run(ContainerArguments.delete(name: name), timeout: Self.controlTimeout)
    }

    /// The container service running and the pinned image present (pulled by digest if missing,
    /// D-028), with exactly the pinned digest.
    private func requireImage() async throws {
        let status = try await runner.run(ContainerArguments.status, timeout: Self.controlTimeout)
        let json = (try? JSONSerialization.jsonObject(with: status.stdout)) as? [String: Any]
        guard status.status == 0, json?["status"] as? String == "running" else {
            throw WebError.unavailable(
                "the container service isn't running (start it with `container system start`)"
            )
        }
        let image = configuration.image
        var inspected = try await runner.run(
            ContainerArguments.imageInspect(image),
            timeout: Self.controlTimeout
        )
        if inspected.status != 0 {
            log.info("the SearXNG image isn't on this Mac; downloading \(image, privacy: .public) (once)")
            let pulled = try await runner.run(ContainerArguments.imagePull(image), timeout: Self.pullTimeout)
            guard pulled.status == 0, !pulled.timedOut else {
                throw WebError.unavailable(
                    "couldn't download the SearXNG image: \(pulled.timedOut ? "timed out" : SandboxOutput.message(pulled.stderr))"
                )
            }
            inspected = try await runner.run(
                ContainerArguments.imageInspect(image),
                timeout: Self.controlTimeout
            )
        }
        guard inspected.status == 0 else { throw WebError.unavailable("the SearXNG image isn't on this Mac") }
        guard
            AppleContainerConfiguration.localDigest(fromInspectJSON: inspected.stdout) == configuration.digest
        else {
            throw WebError.unavailable("the SearXNG image on this Mac is not the pinned build")
        }
    }

    // MARK: - Launch recovery

    /// Removes `mlx-minions-searxng-<pid>` containers whose process is gone (a crash or a kill
    /// left them). A live process's instance (another CLI run, the app) is kept.
    public static func removeLeftovers() async throws -> [String] {
        try await removeLeftovers(runner: LiveContainerCLI(), isAlive: processIsAlive)
    }

    static func removeLeftovers(
        runner: any ContainerCommandRunning,
        isAlive: @Sendable (Int32) -> Bool
    ) async throws -> [String] {
        let listed = try await runner.run(ContainerArguments.list, timeout: controlTimeout)
        guard listed.status == 0 else {
            throw SandboxError.runtimeFailed(SandboxOutput.message(listed.stderr))
        }
        var removed: [String] = []
        for name in try AppleContainerSandbox.containerNames(fromListJSON: listed.stdout) {
            guard let pid = SearXNGArguments.processID(fromName: name), !isAlive(pid) else { continue }
            log.info("removing leftover SearXNG \(name, privacy: .public)")
            _ = try await runner.run(ContainerArguments.delete(name: name), timeout: controlTimeout)
            removed.append(name)
        }
        return removed
    }

    static func processIsAlive(_ pid: Int32) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    // MARK: - Defaults

    /// 32 random bytes as hex.
    static func makeSecret() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let ok = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess
        precondition(ok, "the system random generator failed")
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// A port the kernel reports free on 127.0.0.1 (bound to port 0, read, closed).
    @Sendable static func freeLoopbackPort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw WebError.unavailable("couldn't pick a port for SearXNG") }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound, address.sin_port != 0 else {
            throw WebError.unavailable("couldn't pick a port for SearXNG")
        }
        return UInt16(bigEndian: address.sin_port)
    }

    /// `GET <origin>/healthz` answers 200 within 2 s. Loopback only, no proxy, no redirects.
    @Sendable public static func answersHealthz(_ origin: URL) async -> Bool {
        var request = URLRequest(url: origin.appendingPathComponent("healthz"))
        request.timeoutInterval = 2
        guard let (_, response) = try? await healthSession.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    private static let healthSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 2
        config.timeoutIntervalForResource = 3
        return URLSession(configuration: config)
    }()
}
