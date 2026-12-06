import Foundation
import MinionsEngine
import Synchronization
import Testing

@testable import MinionsContainer

// D-033 step 3: the app-managed SearXNG container. Started on demand with its port published on
// 127.0.0.1 only, a fresh secret each start, ready when /healthz answers; stopped on web off or
// quit; leftovers of dead processes removed at launch; nothing else ever touched.

/// A scripted `container` CLI: records every argument array, answers by subcommand.
private final class StubCLI: ContainerCommandRunning, Sendable {
    struct State {
        var calls: [[String]] = []
        var imagePresent = true
        var digest = SearXNGConfiguration.defaultImageDigest
        var runFails = false
        var listed: [String] = []
    }
    let state = Mutex(State())
    var calls: [[String]] { state.withLock { $0.calls } }

    func run(_ arguments: [String], timeout: Duration) async throws -> ProcessOutput {
        let reply = state.withLock { s -> (Int32, String) in
            s.calls.append(arguments)
            switch (arguments.first, arguments.dropFirst().first) {
            case ("system", _): return (0, #"{"status":"running"}"#)
            case ("image", "inspect"):
                guard s.imagePresent else { return (1, "") }
                return (0, #"[{"configuration":{"descriptor":{"digest":"\#(s.digest)"}}}]"#)
            case ("image", "pull"):
                s.imagePresent = true
                return (0, "")
            case ("run", _): return (s.runFails ? 1 : 0, "")
            case ("list", _):
                let rows = s.listed.map { #"{"configuration":{"id":"\#($0)"}}"# }
                return (0, "[" + rows.joined(separator: ",") + "]")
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

private final class Health: Sendable {
    let healthy = Mutex(true)
    let checks = Mutex(0)
    func check(_ url: URL) async -> Bool {
        checks.withLock { $0 += 1 }
        return healthy.withLock { $0 }
    }
}

@Suite struct SearXNGServiceTests {
    private func service(_ cli: StubCLI, _ health: Health, port: UInt16 = 18_901) -> SearXNGService {
        SearXNGService(
            runner: cli,
            processID: 4242,
            pickPort: { port },
            isHealthy: { await health.check($0) },
            readyTimeout: .milliseconds(200),
            pollInterval: .milliseconds(10)
        )
    }

    @Test func runArgumentsPublishOnLoopbackOnlyWithAFreshSecretAndNoMounts() throws {
        let config = SearXNGConfiguration()
        try config.validate()
        let argv = SearXNGArguments.run(name: "mlx-minions-searxng-7", port: 18_901, secret: "s", config)
        let publish = try #require(argv.firstIndex(of: "--publish"))
        #expect(argv[publish + 1] == "127.0.0.1:18901:8080")
        #expect(argv.filter { $0 == "--publish" }.count == 1)
        #expect(argv.contains("SEARXNG_SECRET=s"))
        for flag in ["--mount", "-v", "--volume", "--publish-socket", "--ssh", "--privileged", "--cap-add"] {
            #expect(!argv.contains(flag))
        }
        #expect(argv.last == config.image)
        #expect(config.image.hasPrefix("docker.io/fiditenemininet/mlx-minions-searxng@sha256:"))
    }

    @Test func aFloatingImageIsRefused() {
        #expect(throws: SandboxError.self) {
            try SearXNGConfiguration(image: "docker.io/searxng/searxng:latest").validate()
        }
    }

    @Test func secretsAreFreshAndLong() {
        let a = SearXNGService.makeSecret()
        let b = SearXNGService.makeSecret()
        #expect(a != b)
        #expect(a.count == 64 && a.allSatisfy(\.isHexDigit))
    }

    @Test func namesCarryTheProcessAndOnlyOursAreRecognised() {
        #expect(SearXNGArguments.name(processID: 4242) == "mlx-minions-searxng-4242")
        #expect(SearXNGArguments.processID(fromName: "mlx-minions-searxng-4242") == 4242)
        #expect(SearXNGArguments.processID(fromName: "mlx-minions-searxng-") == nil)
        #expect(SearXNGArguments.processID(fromName: "mlx-minions-searxng-12x") == nil)
        #expect(SearXNGArguments.processID(fromName: "minions-svc-searxng") == nil)
        #expect(SearXNGArguments.processID(fromName: "mlx-minions-task-4242") == nil)
    }

    @Test func startsOnceOnDemandAndReturnsTheLoopbackOrigin() async throws {
        let cli = StubCLI()
        let health = Health()
        let svc = service(cli, health)
        #expect(cli.calls.isEmpty)  // nothing until asked
        async let a = svc.origin()
        async let b = svc.origin()
        let (first, second) = try await (a, b)
        #expect(first.absoluteString == "http://127.0.0.1:18901")
        #expect(second == first)
        #expect(cli.calls.filter { $0.first == "run" }.count == 1)
        _ = try await svc.origin()
        #expect(cli.calls.filter { $0.first == "run" }.count == 1)
    }

    @Test func aMissingImageIsPulledByDigestOnly() async throws {
        let cli = StubCLI()
        cli.state.withLock { $0.imagePresent = false }
        _ = try await service(cli, Health()).origin()
        let pull = try #require(cli.calls.first { $0.starts(with: ["image", "pull"]) })
        #expect(pull.last == SearXNGConfiguration.defaultImage)
    }

    @Test func anImageWithAnotherDigestIsRefusedAndNothingRuns() async {
        let cli = StubCLI()
        cli.state.withLock { $0.digest = "sha256:" + String(repeating: "0", count: 64) }
        await #expect(throws: WebError.self) { _ = try await service(cli, Health()).origin() }
        #expect(!cli.calls.contains { $0.first == "run" })
    }

    @Test func notReadyInTimeDeletesTheContainerAndFails() async {
        let cli = StubCLI()
        let health = Health()
        health.healthy.withLock { $0 = false }
        let svc = service(cli, health)
        await #expect(throws: WebError.self) { _ = try await svc.origin() }
        #expect(cli.calls.last == ["delete", "--force", "mlx-minions-searxng-4242"])
    }

    @Test func aFailedRunLeavesNothingBehind() async {
        let cli = StubCLI()
        cli.state.withLock { $0.runFails = true }
        await #expect(throws: WebError.self) { _ = try await service(cli, Health()).origin() }
        #expect(cli.calls.last == ["delete", "--force", "mlx-minions-searxng-4242"])
    }

    @Test func aDeadInstanceIsReplacedOnTheNextAsk() async throws {
        let cli = StubCLI()
        let health = Health()
        let ports = Mutex([UInt16(18_901), 18_902, 18_903])
        let svc = SearXNGService(
            runner: cli,
            processID: 4242,
            pickPort: { ports.withLock { $0.removeFirst() } },
            isHealthy: { await health.check($0) },
            readyTimeout: .milliseconds(200),
            pollInterval: .milliseconds(10)
        )
        #expect(try await svc.origin().port == 18_901)
        health.healthy.withLock { $0 = false }
        // Dead now: the next ask deletes it and starts again (and fails here: still unhealthy).
        await #expect(throws: WebError.self) { _ = try await svc.origin() }
        health.healthy.withLock { $0 = true }
        #expect(try await svc.origin().port == 18_903)
        #expect(cli.calls.filter { $0.first == "run" }.count == 3)
        #expect(cli.calls.filter { $0.first == "delete" }.count == 2)
    }

    @Test func stopDeletesOurContainerAndIsIdempotent() async throws {
        let cli = StubCLI()
        let svc = service(cli, Health())
        await svc.stop()
        #expect(!cli.calls.contains { $0.first == "delete" })  // never started: nothing to stop
        _ = try await svc.origin()
        await svc.stop()
        await svc.stop()
        #expect(
            cli.calls.filter { $0.first == "delete" } == [["delete", "--force", "mlx-minions-searxng-4242"]]
        )
        #expect(await svc.isRunning == false)
    }

    @Test func leftoversOfDeadProcessesAreRemovedAndNothingElse() async throws {
        let cli = StubCLI()
        cli.state.withLock {
            $0.listed = [
                "mlx-minions-searxng-111", "mlx-minions-searxng-222", "mlx-minions-task-x",
                "minions-svc-searxng", "searxng",
            ]
        }
        let removed = try await SearXNGService.removeLeftovers(runner: cli) { $0 == 222 }
        #expect(removed == ["mlx-minions-searxng-111"])
        #expect(
            cli.calls.filter { $0.first == "delete" } == [["delete", "--force", "mlx-minions-searxng-111"]]
        )
    }
}
