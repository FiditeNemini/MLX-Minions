import Foundation
import MinionsEngine

// p8-exits slice C (ST-005, D-054): the app-managed exit container. One per process, from the
// combined exit image (D-053, `sandbox/exit/`), named `mlx-minions-exit-<pid>`. Its SOCKS5 ports
// are published on 127.0.0.1 only (fresh ports each start): 1080 for WireGuard (wireproxy), 9050
// for Tor. Hardened run: no capabilities, read-only root, /tmp a tmpfs, non-root user from the
// image, no mounts. The WireGuard config reaches the container through the CLI's environment
// (`--env MINIONS_WG_CONFIG_B64` names the variable; the value is never in an argument list).
// Like the managed SearXNG it is a host-side service, not a sandbox; the model never sees it.
// Ready only once every client it runs carries traffic; until then the proxy refuses everything.

/// Trusted configuration for the managed exit. Nothing here comes from the model.
public struct ExitConfiguration: Sendable, Equatable {
    public static let namePrefix = "mlx-minions-exit-"
    /// Published 23 Nov (sandbox/exit-image.txt): built by `Scripts/build-exit-image.sh`, Trivy 0.
    /// A rebuild changes the digest: scan, push under a new date tag, update both.
    public static let defaultRepository = "docker.io/fiditenemininet/mlx-minions-exit"
    public static let defaultDigest =
        "sha256:d2962c4dbf45adc87b2c8fc8f4139c4fdd3ff0ccb06bbeb7e04758bf98e6bea4"
    public static let defaultImage = defaultRepository + "@" + defaultDigest
    public static let vpnPort = 1080
    public static let torPort = 9050

    public var image: String
    /// The local image must have exactly this digest: a different build is refused.
    public var digest: String
    public var cpus: Int
    public var memoryMiB: Int

    public init(
        image: String = Self.defaultImage,
        digest: String = Self.defaultDigest,
        cpus: Int = 1,
        memoryMiB: Int = 512
    ) {
        self.image = image
        self.digest = digest
        self.cpus = cpus
        self.memoryMiB = memoryMiB
    }

    public func validate() throws(SandboxError) {
        guard AppleContainerConfiguration.isDigest(digest), !image.isEmpty, !image.hasPrefix("-"),
            !image.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F })
        else { throw .invalidConfiguration("the exit image must be named and pinned by digest") }
        guard (1...8).contains(cpus), (128...4096).contains(memoryMiB) else {
            throw .invalidConfiguration("the exit's limits are out of range")
        }
    }
}

/// The `container` CLI argument arrays for the managed exit: pure, so they are unit tested.
enum ExitArguments {
    static let configVariable = "MINIONS_WG_CONFIG_B64"

    static func name(processID: Int32) -> String { ExitConfiguration.namePrefix + String(processID) }

    static func processID(fromName name: String) -> Int32? {
        guard name.hasPrefix(ExitConfiguration.namePrefix) else { return nil }
        let digits = name.dropFirst(ExitConfiguration.namePrefix.count)
        guard !digits.isEmpty, digits.count <= 10, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber)
        else { return nil }
        return Int32(digits)
    }

    static let piaUserVariable = "PIA_USER"
    static let piaPasswordVariable = "PIA_PASS"
    static let piaAdapter = "/usr/local/bin/minions-pia-wg"

    /// The VPN part of a run, without its secrets: which variables to name, and fixed values.
    enum VPNArguments: Equatable {
        case config
        case pia(region: String)
    }

    static func run(
        name: String,
        mode: ManagedExitMode,
        vpnPort: UInt16?,
        torPort: UInt16?,
        vpn: VPNArguments = .config,
        _ c: ExitConfiguration
    ) -> [String] {
        var argv = [
            "run", "--detach", "--progress", "none",
            "--name", name,
            "--cap-drop", "ALL",
            "--read-only",
            "--tmpfs", "/tmp",
            "--cpus", String(c.cpus),
            "--memory", "\(c.memoryMiB)M",
            "--env", "MINIONS_EXIT_MODE=\(mode.containerMode)",
        ]
        if mode.usesVPN, let vpnPort {
            argv += ["--publish", "127.0.0.1:\(vpnPort):\(ExitConfiguration.vpnPort)"]
            // Names only for secrets: the CLI copies each value from its own environment.
            switch vpn {
            case .config: argv += ["--env", configVariable]
            case .pia(let region):
                argv += [
                    "--env", "MINIONS_WG_SOURCE=pia", "--env", "MINIONS_PIA_REGION=\(region)",
                    "--env", piaUserVariable, "--env", piaPasswordVariable,
                ]
            }
        }
        if mode.usesTor, let torPort {
            argv += ["--publish", "127.0.0.1:\(torPort):\(ExitConfiguration.torPort)"]
        }
        argv.append(c.image)
        return argv
    }

    /// A one-off run of the PIA adapter listing WireGuard regions (no credentials).
    static func piaRegions(_ c: ExitConfiguration) -> [String] {
        [
            "run", "--rm", "--progress", "none", "--read-only", "--cap-drop", "ALL",
            "--cpus", "1", "--memory", "256M",
            "--entrypoint", piaAdapter, c.image, "regions",
        ]
    }

    static func logs(name: String) -> [String] { ["logs", name] }

    /// The container's state from `container list --all --format json`, or nil if absent.
    static func state(of name: String, listJSON: Data) -> String? {
        guard let rows = try? JSONSerialization.jsonObject(with: listJSON) as? [[String: Any]] else {
            return nil
        }
        for row in rows {
            guard let configuration = row["configuration"] as? [String: Any],
                configuration["id"] as? String == name
            else { continue }
            return (row["status"] as? [String: Any])?["state"] as? String
        }
        return nil
    }

    static func tail(_ data: Data, lines: Int) -> String {
        String(decoding: data.suffix(16 << 10), as: UTF8.self).split(separator: "\n").suffix(lines)
            .map { String($0.unicodeScalars.filter { $0.value >= 0x20 || $0 == "\t" }.prefix(300)) }
            .joined(separator: "\n")
    }

    /// Why the exit stopped, from its log: the adapter's or supervisor's own last line, clipped.
    static func reason(fromLogs data: Data) -> String? {
        let lines = String(decoding: data.suffix(16 << 10), as: UTF8.self).split(separator: "\n")
        let line =
            lines.last { $0.hasPrefix("PIA:") } ?? lines.last {
                $0.hasPrefix("/bin/sh:") || $0.contains("[err]")
            }
            ?? lines.last { $0.hasPrefix("minions-") }
        return line.map { String($0.unicodeScalars.filter { $0.value >= 0x20 }.prefix(200)) }
    }
}

public enum ExitServiceError: Error, Equatable, Sendable, LocalizedError {
    case needsWireGuardConfig
    case badRegion
    case unavailable(String)

    public var errorDescription: String? {
        switch self {
        case .needsWireGuardConfig:
            "This exit mode needs a VPN: import a WireGuard config, or save a PIA account and pick a region."
        case .badRegion: "That PIA region isn't one PIA lists."
        case .unavailable(let why): why.prefix(1).uppercased() + why.dropFirst() + "."
        }
    }
}

/// The app-managed exit for this process. `start` replaces any running instance, waits until
/// each client carries traffic and returns the loopback addresses; `check` re-probes them;
/// `stop` deletes the container.
public actor ExitService {
    static let controlTimeout: Duration = .seconds(30)
    static let startTimeout: Duration = .seconds(120)

    /// How readiness is proven for one client: `isTor` picks the probe (a Tor circuit vs. a
    /// lookup through the VPN). Injected so tests need no container or network.
    public typealias Probe = @Sendable (SocksEndpoint, _ isTor: Bool) async -> Bool

    public let configuration: ExitConfiguration
    private let runner: any ContainerCommandRunning
    private let name: String
    private let pickPort: @Sendable () throws -> UInt16
    private let probe: Probe
    private let readyTimeout: Duration
    private let pollInterval: Duration

    public private(set) var running: (mode: ManagedExitMode, endpoints: ManagedExitEndpoints)?

    public init(configuration: ExitConfiguration = ExitConfiguration(), probe: @escaping Probe) {
        self.init(configuration: configuration, runner: LiveContainerCLI(), probe: probe)
    }

    init(
        configuration: ExitConfiguration = ExitConfiguration(),
        runner: any ContainerCommandRunning,
        processID: Int32 = ProcessInfo.processInfo.processIdentifier,
        pickPort: @escaping @Sendable () throws -> UInt16 = SearXNGService.freeLoopbackPort,
        probe: @escaping Probe,
        readyTimeout: Duration = .seconds(150),
        pollInterval: Duration = .seconds(1)
    ) {
        self.configuration = configuration
        self.runner = runner
        self.name = ExitArguments.name(processID: processID)
        self.pickPort = pickPort
        self.probe = probe
        self.readyTimeout = readyTimeout
        self.pollInterval = pollInterval
    }

    public var containerName: String { name }

    /// Starts the exit in `mode` (replacing a running one) and returns its addresses once every
    /// client carries traffic. Throws, with nothing left running, if it can't.
    public func start(mode: ManagedExitMode, vpn: VPNCredentials?) async throws -> ManagedExitEndpoints {
        if mode.usesVPN, vpn == nil { throw ExitServiceError.needsWireGuardConfig }
        if case .pia(_, _, let region) = vpn, !PIARegion.isValidID(region) {
            throw ExitServiceError.badRegion
        }
        await stop()
        do { try configuration.validate() } catch {
            throw ExitServiceError.unavailable(error.localizedDescription)
        }
        try await requireImage()
        let vpnPort = mode.usesVPN ? try pickPort() : nil
        let torPort = mode.usesTor ? try pickPort() : nil
        let endpoints = ManagedExitEndpoints(
            vpn: vpnPort.flatMap { SocksEndpoint("127.0.0.1:\($0)") },
            tor: torPort.flatMap { SocksEndpoint("127.0.0.1:\($0)") }
        )
        log.info(
            "starting the managed exit (\(mode.containerMode, privacy: .public)); boots a VM, Tor takes ~15 s"
        )
        var environment: [String: String] = [:]
        var vpnArguments = ExitArguments.VPNArguments.config
        if mode.usesVPN, let vpn {
            switch vpn {
            case .config(let config): environment[ExitArguments.configVariable] = config.base64
            case .pia(let user, let password, let region):
                environment[ExitArguments.piaUserVariable] = String(decoding: user.bytes, as: UTF8.self)
                environment[ExitArguments.piaPasswordVariable] = String(
                    decoding: password.bytes,
                    as: UTF8.self
                )
                vpnArguments = .pia(region: region)
            }
        }
        let created = try await runner.run(
            ExitArguments.run(
                name: name,
                mode: mode,
                vpnPort: vpnPort,
                torPort: torPort,
                vpn: vpnArguments,
                configuration
            ),
            timeout: Self.startTimeout,
            environment: environment
        )
        guard created.status == 0, !created.timedOut else {
            await delete()
            throw ExitServiceError.unavailable(
                "the exit didn't start: \(created.timedOut ? "timed out" : SandboxOutput.message(created.stderr))"
            )
        }
        let clock = ContinuousClock()
        let deadline = clock.now + readyTimeout
        var polls = 0
        while clock.now < deadline, !Task.isCancelled {
            if await carriesTraffic(endpoints) {
                log.info("managed exit ready")
                running = (mode, endpoints)
                return endpoints
            }
            polls += 1
            // A client that gave up (a refused PIA sign-in, a bad config) stops the container:
            // say why at once instead of waiting out the deadline.
            if polls % 3 == 0, let why = await stoppedReason() {
                await delete()
                throw ExitServiceError.unavailable("the exit stopped: \(why)")
            }
            try? await Task.sleep(for: pollInterval)
        }
        await delete()
        throw ExitServiceError.unavailable(
            mode.usesVPN
                ? "the exit didn't carry traffic in time (check the WireGuard config and that the server answers)"
                : "Tor didn't connect in time"
        )
    }

    /// Whether the running exit still carries traffic (false when none is running).
    public func check() async -> Bool {
        guard let running else { return false }
        return await carriesTraffic(running.endpoints)
    }

    /// Deletes our container if one was started. Safe to call any number of times.
    public func stop() async {
        guard running != nil else { return }
        running = nil
        log.info("stopping the managed exit")
        await delete()
    }

    private func carriesTraffic(_ endpoints: ManagedExitEndpoints) async -> Bool {
        if let vpn = endpoints.vpn, !(await probe(vpn, false)) { return false }
        if let tor = endpoints.tor, !(await probe(tor, true)) { return false }
        return true
    }

    /// Nil while the container runs; else the reason from its log (or a generic one).
    private func stoppedReason() async -> String? {
        guard let listed = try? await runner.run(ContainerArguments.list, timeout: Self.controlTimeout),
            listed.status == 0,
            let state = ExitArguments.state(of: name, listJSON: listed.stdout), state != "running"
        else { return nil }
        let logs = try? await runner.run(ExitArguments.logs(name: name), timeout: Self.controlTimeout)
        let text = logs.map { $0.stdout + $0.stderr } ?? Data()
        // The entry program filters destination names and Tor logs safely: the tail is kept in
        // the Mac's log for diagnosis (it never reaches the model).
        let tail = ExitArguments.tail(text, lines: 15)
        log.error("the managed exit stopped while starting; last lines:\n\(tail, privacy: .public)")
        return ExitArguments.reason(fromLogs: text)
            ?? "a VPN or Tor client ended (see the container's log)"
    }

    /// PIA's WireGuard regions, from a one-off run of the adapter in the exit image.
    public func piaRegions() async throws -> [PIARegion] {
        try await requireImage()
        let out = try await runner.run(ExitArguments.piaRegions(configuration), timeout: .seconds(90))
        guard out.status == 0, !out.timedOut else {
            throw ExitServiceError.unavailable(
                "couldn't load PIA's region list: \(out.timedOut ? "timed out" : SandboxOutput.message(out.stderr))"
            )
        }
        let regions = PIARegion.parseList(out.stdout)
        guard !regions.isEmpty else { throw ExitServiceError.unavailable("PIA's region list was empty") }
        return regions
    }

    private func delete() async {
        _ = try? await runner.run(ContainerArguments.delete(name: name), timeout: Self.controlTimeout)
    }

    /// The container service running and the exit image present with the pinned digest, pulled
    /// by that digest when missing.
    private func requireImage() async throws {
        let status = try await runner.run(ContainerArguments.status, timeout: Self.controlTimeout)
        let json = (try? JSONSerialization.jsonObject(with: status.stdout)) as? [String: Any]
        guard status.status == 0, json?["status"] as? String == "running" else {
            throw ExitServiceError.unavailable(
                "the container service isn't running (start it with `container system start`)"
            )
        }
        var inspected = try await runner.run(
            ContainerArguments.imageInspect(configuration.image),
            timeout: Self.controlTimeout
        )
        if inspected.status != 0, configuration.image.contains("@sha256:") {
            // Published images are downloaded once, by digest only (like SearXNG, D-028).
            log.info(
                "the exit image isn't on this Mac; downloading \(self.configuration.image, privacy: .public) (once)"
            )
            let pulled = try await runner.run(
                ContainerArguments.imagePull(configuration.image),
                timeout: .seconds(1800)
            )
            guard pulled.status == 0, !pulled.timedOut else {
                throw ExitServiceError.unavailable(
                    "couldn't download the exit image: \(pulled.timedOut ? "timed out" : SandboxOutput.message(pulled.stderr))"
                )
            }
            inspected = try await runner.run(
                ContainerArguments.imageInspect(configuration.image),
                timeout: Self.controlTimeout
            )
        }
        guard inspected.status == 0 else {
            throw ExitServiceError.unavailable("the exit image isn't on this Mac")
        }
        guard
            AppleContainerConfiguration.localDigest(fromInspectJSON: inspected.stdout) == configuration.digest
        else { throw ExitServiceError.unavailable("the exit image on this Mac is not the scanned build") }
    }

    // MARK: - Launch recovery

    /// Removes `mlx-minions-exit-<pid>` containers whose process is gone.
    public static func removeLeftovers() async throws -> [String] {
        try await removeLeftovers(runner: LiveContainerCLI(), isAlive: SearXNGService.processIsAlive)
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
            guard let pid = ExitArguments.processID(fromName: name), !isAlive(pid) else { continue }
            log.info("removing leftover exit \(name, privacy: .public)")
            _ = try await runner.run(ContainerArguments.delete(name: name), timeout: controlTimeout)
            removed.append(name)
        }
        return removed
    }
}
