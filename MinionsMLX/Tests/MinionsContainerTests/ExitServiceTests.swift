import Foundation
import MinionsEngine
import Synchronization
import Testing

@testable import MinionsContainer

// p8-exits slice C (D-054): the app-managed exit container, on a scripted CLI.

private final class ExitCLI: ContainerCommandRunning, Sendable {
    struct State {
        var calls: [[String]] = []
        var environments: [[String: String]] = []
        var imagePresent = true
        var digest = ExitConfiguration.defaultDigest
        var runFails = false
        var listed: [String] = []
        /// Our container shows as stopped, with this log.
        var stoppedLog: String?
        var regions = "nz\tNZ\tNew Zealand\naus_melbourne\tAU\tAU Melbourne\n"
    }
    let state = Mutex(State())
    var calls: [[String]] { state.withLock { $0.calls } }

    func run(_ arguments: [String], timeout: Duration) async throws -> ProcessOutput {
        try await run(arguments, timeout: timeout, environment: [:])
    }

    func run(_ arguments: [String], timeout: Duration, environment: [String: String]) async throws
        -> ProcessOutput
    {
        let reply = state.withLock { s -> (Int32, String) in
            s.calls.append(arguments)
            s.environments.append(environment)
            switch (arguments.first, arguments.dropFirst().first) {
            case ("system", _): return (0, #"{"status":"running"}"#)
            case ("image", "inspect"):
                guard s.imagePresent else { return (1, "") }
                return (0, #"[{"configuration":{"descriptor":{"digest":"\#(s.digest)"}}}]"#)
            case ("image", "pull"):
                s.imagePresent = true
                return (0, "")
            case ("run", _) where arguments.contains("regions"): return (0, s.regions)
            case ("run", _): return (s.runFails ? 1 : 0, "")
            case ("list", _):
                var rows = s.listed.map { #"{"configuration":{"id":"\#($0)"}}"# }
                if s.stoppedLog != nil {
                    rows.append(
                        #"{"configuration":{"id":"mlx-minions-exit-77"},"status":{"state":"stopped"}}"#
                    )
                }
                return (0, "[" + rows.joined(separator: ",") + "]")
            case ("logs", _): return (0, s.stoppedLog ?? "")
            default: return (0, "")
            }
        }
        return ProcessOutput(
            status: reply.0,
            stdout: Data(reply.1.utf8),
            stderr: Data(reply.0 == 0 ? [] : Array("boom".utf8)),
            stdoutBytes: reply.1.utf8.count,
            stderrBytes: 0,
            timedOut: false,
            duration: .zero
        )
    }
}

private final class Probes: Sendable {
    let vpnOK = Mutex(true)
    let torOK = Mutex(true)
    let seen = Mutex<[(String, Bool)]>([])
    func probe(_ socks: SocksEndpoint, _ isTor: Bool) async -> Bool {
        seen.withLock { $0.append((socks.description, isTor)) }
        return isTor ? torOK.withLock { $0 } : vpnOK.withLock { $0 }
    }
}

@Suite struct ExitServiceTests {
    static let wg = try! WireGuardConfig(
        text: """
            [Interface]
            PrivateKey = \(Data(repeating: 1, count: 32).base64EncodedString())
            Address = 10.2.0.2/32
            [Peer]
            PublicKey = \(Data(repeating: 2, count: 32).base64EncodedString())
            Endpoint = 203.0.113.9:51820
            """
    )

    private func service(_ cli: ExitCLI, _ probes: Probes) -> ExitService {
        let ports = Mutex<[UInt16]>([18_001, 18_002, 18_003, 18_004, 18_005, 18_006])
        return ExitService(
            runner: cli,
            processID: 77,
            pickPort: { ports.withLock { $0.removeFirst() } },
            probe: { await probes.probe($0, $1) },
            readyTimeout: .milliseconds(200),
            pollInterval: .milliseconds(10)
        )
    }

    @Test func runArgumentsAreHardenedLoopbackOnlyAndCarryNoSecret() {
        let argv = ExitArguments.run(
            name: "mlx-minions-exit-7",
            mode: .torOverVPN,
            vpnPort: 18_001,
            torPort: 18_002,
            ExitConfiguration()
        )
        for flag in ["--read-only", "--detach"] { #expect(argv.contains(flag)) }
        #expect(argv[argv.firstIndex(of: "--cap-drop")! + 1] == "ALL")
        #expect(argv[argv.firstIndex(of: "--tmpfs")! + 1] == "/tmp")
        let publishes = argv.indices.filter { argv[$0] == "--publish" }.map { argv[$0 + 1] }
        #expect(publishes == ["127.0.0.1:18001:1080", "127.0.0.1:18002:9050"])
        let envs = argv.indices.filter { argv[$0] == "--env" }.map { argv[$0 + 1] }
        #expect(envs == ["MINIONS_EXIT_MODE=vpn+tor", "MINIONS_WG_CONFIG_B64"])
        #expect(!argv.contains { $0.contains("PrivateKey") || $0.contains(Self.wg.base64) })
        #expect(!argv.contains("--volume") && !argv.contains("--mount"))
        #expect(argv.last == ExitConfiguration.defaultImage)

        let tor = ExitArguments.run(name: "n", mode: .tor, vpnPort: nil, torPort: 18_009, ExitConfiguration())
        #expect(!tor.contains("MINIONS_WG_CONFIG_B64"))
        #expect(tor.filter { $0 == "--publish" }.count == 1)
    }

    @Test func startPassesTheConfigThroughTheEnvironmentAndWaitsForBothClients() async throws {
        let cli = ExitCLI()
        let probes = Probes()
        let svc = service(cli, probes)
        let endpoints = try await svc.start(mode: .vpnAndTor, vpn: .config(Self.wg))
        #expect(endpoints.vpn?.description == "127.0.0.1:18001")
        #expect(endpoints.tor?.description == "127.0.0.1:18002")
        #expect(endpoints.clearnetExit == .vpn(SocksEndpoint("127.0.0.1:18001")!))
        let runIndex = try #require(cli.calls.firstIndex { $0.first == "run" })
        let environment = cli.state.withLock { $0.environments[runIndex] }
        #expect(environment == ["MINIONS_WG_CONFIG_B64": Self.wg.base64])
        #expect(probes.seen.withLock { $0 }.map(\.1) == [false, true])
        #expect(await svc.check())
        #expect(await svc.running?.mode == .vpnAndTor)
    }

    @Test func vpnModesNeedAConfigAndTorOnlyDoesNot() async throws {
        let svc = service(ExitCLI(), Probes())
        await #expect(throws: ExitServiceError.needsWireGuardConfig) {
            try await svc.start(mode: .vpn, vpn: nil)
        }
        let endpoints = try await svc.start(mode: .tor, vpn: nil)
        #expect(endpoints.vpn == nil)
        #expect(endpoints.clearnetExit == .direct)
    }

    @Test func anExitThatNeverCarriesTrafficIsDeletedAndReported() async throws {
        let cli = ExitCLI()
        let probes = Probes()
        probes.torOK.withLock { $0 = false }
        let svc = service(cli, probes)
        await #expect(throws: ExitServiceError.self) { try await svc.start(mode: .tor, vpn: nil) }
        #expect(cli.calls.last == ["delete", "--force", "mlx-minions-exit-77"])
        #expect(await svc.running == nil)
        #expect(await svc.check() == false)
    }

    @Test func aMissingImageIsPulledByDigestAndADifferentOneRefused() async throws {
        let cli = ExitCLI()
        cli.state.withLock { $0.imagePresent = false }
        let svc = service(cli, Probes())
        // Missing: pulled by digest (the stub's pull makes it present), then checked.
        _ = try await svc.start(mode: .tor, vpn: nil)
        #expect(
            cli.calls.contains {
                $0.first == "image" && $0.dropFirst().first == "pull"
                    && $0.last == ExitConfiguration.defaultImage
            }
        )
        await svc.stop()
        cli.state.withLock {
            $0.imagePresent = true
            $0.digest = "sha256:" + String(repeating: "0", count: 64)
        }
        await #expect(throws: ExitServiceError.self) { try await svc.start(mode: .tor, vpn: nil) }
        #expect(cli.calls.filter { $0.first == "run" }.count == 1)  // only the pulled, matching one
    }

    @Test func restartingReplacesTheRunningExitAndStopDeletesIt() async throws {
        let cli = ExitCLI()
        let svc = service(cli, Probes())
        _ = try await svc.start(mode: .tor, vpn: nil)
        _ = try await svc.start(mode: .vpn, vpn: .config(Self.wg))
        #expect(cli.calls.filter { $0.first == "delete" }.count == 1)
        await svc.stop()
        await svc.stop()
        #expect(cli.calls.filter { $0.first == "delete" }.count == 2)
    }

    @Test func leftoversOfDeadProcessesAreRemovedAndNothingElse() async throws {
        let cli = ExitCLI()
        cli.state.withLock {
            $0.listed = [
                "mlx-minions-exit-10", "mlx-minions-exit-11", "mlx-minions-exit-x", "minions-svc-tor",
                "mlx-minions-searxng-10",
            ]
        }
        let removed = try await ExitService.removeLeftovers(runner: cli, isAlive: { $0 == 11 })
        #expect(removed == ["mlx-minions-exit-10"])
    }

    // D-055: a PIA account as the VPN source.
    @Test func piaRunsNameItsSecretsAndPassThemThroughTheEnvironment() async throws {
        let argv = ExitArguments.run(
            name: "n",
            mode: .vpn,
            vpnPort: 18_001,
            torPort: nil,
            vpn: .pia(region: "nz"),
            ExitConfiguration()
        )
        let envs = argv.indices.filter { argv[$0] == "--env" }.map { argv[$0 + 1] }
        #expect(
            envs == [
                "MINIONS_EXIT_MODE=vpn", "MINIONS_WG_SOURCE=pia", "MINIONS_PIA_REGION=nz", "PIA_USER",
                "PIA_PASS",
            ]
        )
        let cli = ExitCLI()
        let svc = service(cli, Probes())
        _ = try await svc.start(
            mode: .vpn,
            vpn: .pia(user: Secret("p1234567"), password: Secret("hunter2"), region: "nz")
        )
        let runIndex = try #require(cli.calls.firstIndex { $0.first == "run" })
        #expect(!cli.calls[runIndex].contains { $0.contains("hunter2") || $0.contains("p1234567") })
        #expect(
            cli.state.withLock { $0.environments[runIndex] } == [
                "PIA_USER": "p1234567", "PIA_PASS": "hunter2",
            ]
        )
        await #expect(throws: ExitServiceError.badRegion) {
            try await svc.start(
                mode: .vpn,
                vpn: .pia(user: Secret("u"), password: Secret("p"), region: "x y")
            )
        }
    }

    @Test func aRefusedSignInFailsFastWithTheAdaptersReason() async throws {
        let cli = ExitCLI()
        cli.state.withLock { $0.stoppedLog = "minions-exit: mode vpn\nPIA: login failed (401)\n" }
        let probes = Probes()
        probes.vpnOK.withLock { $0 = false }
        let svc = ExitService(
            runner: cli,
            processID: 77,
            pickPort: { 18_001 },
            probe: { await probes.probe($0, $1) },
            readyTimeout: .seconds(30),
            pollInterval: .milliseconds(5)
        )
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: ExitServiceError.unavailable("the exit stopped: PIA: login failed (401)")) {
            try await svc.start(mode: .vpn, vpn: .pia(user: Secret("u"), password: Secret("p"), region: "nz"))
        }
        #expect(clock.now - start < .seconds(5))
        #expect(cli.calls.last == ["delete", "--force", "mlx-minions-exit-77"])
    }

    @Test func piaRegionsComeFromAOneOffRunOfTheAdapter() async throws {
        let cli = ExitCLI()
        let regions = try await service(cli, Probes()).piaRegions()
        #expect(regions.map(\.id) == ["aus_melbourne", "nz"])
        let run = try #require(cli.calls.first { $0.first == "run" })
        #expect(run.contains("--rm") && run.contains("--read-only"))
        #expect(run[run.firstIndex(of: "--entrypoint")! + 1] == "/usr/local/bin/minions-pia-wg")
        #expect(run.last == "regions")
    }
}
