import Foundation
import MinionsEngine
import Testing

@testable import MinionsContainer

// ST-001: the argument arrays given to the `container` CLI, and parsing of what it returns.

@Suite struct ContainerArgumentsTests {
    let task = UUID(uuidString: "0C1D2E3F-4A5B-4C6D-8E9F-A0B1C2D3E4F5")!
    let config = AppleContainerConfiguration()

    /// Flags that would share anything of the host with the sandbox, or open it to the network.
    let forbidden: Set<String> = [
        "--mount", "-v", "--volume", "--publish", "-p", "--publish-socket", "--ssh", "--rosetta",
        "--virtualization", "--cap-add", "-e", "--env-file", "--dns", "--kernel", "--init-image",
        "--privileged", "--network=default", "--all", "-a",
    ]

    @Test func createIsOfflineUnmountedAndNamedWithThePrefix() throws {
        try config.validate()
        let name = ContainerArguments.name(for: task)
        #expect(name == "mlx-minions-task-0c1d2e3f-4a5b-4c6d-8e9f-a0b1c2d3e4f5")
        let argv = ContainerArguments.create(name: name, config)
        #expect(argv.allSatisfy { !forbidden.contains($0) })
        #expect(
            !argv.contains {
                $0.hasPrefix("--mount") || $0.hasPrefix("--volume") || $0.hasPrefix("--publish")
            }
        )
        #expect(argv.first == "run" && argv.contains("--detach"))
        #expect(argv.adjacent("--name", name))
        let owner = "com.willdee.minions.owner-pid=\(ProcessInfo.processInfo.processIdentifier)"
        #expect(argv.adjacent("--label", owner) && argv.filter { $0 == "--label" }.count == 1)
        #expect(argv.adjacent("--network", "none") && argv.contains("--no-dns"))
        #expect(argv.filter { $0 == "--network" }.count == 1)
        #expect(argv.adjacent("--user", "65532:65532") && argv.adjacent("--cap-drop", "ALL"))
        #expect(argv.adjacent("--cpus", "2") && argv.adjacent("--memory", "2048M"))
        #expect(argv.adjacent("--ulimit", "nproc=256:256"))
        #expect(argv.contains("--read-only") && argv.adjacent("--tmpfs", "/tmp"))
        // Fixed values only, nothing of the host's: HOME on the tmpfs, and npm told not to retry
        // fetches, so offline it fails in seconds rather than past a command timeout.
        #expect(argv.filter { $0 == "--env" }.count == 2 && argv.adjacent("--env", "HOME=/tmp"))
        #expect(argv.adjacent("--env", "npm_config_fetch_retries=0"))
        #expect(
            Array(argv.suffix(2)) == [config.image, "infinity"] && argv.adjacent("--entrypoint", "/bin/sleep")
        )
    }

    // ST-003: the default is the local toolchain image, pinned by the digest recorded when it was
    // scanned.
    // ST-003, D-028: the default is the published toolchain image, named by the digest recorded
    // when it was scanned; that exact reference is what may be pulled.
    @Test func theDefaultImageIsTheScannedToolchainBuildByDigest() throws {
        let record = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("sandbox/toolchain-image.txt")
        let text = try String(contentsOf: record, encoding: .utf8)
        #expect(text.contains("default: \(AppleContainerConfiguration.defaultImage)\n"))
        #expect(text.contains("digest: \(AppleContainerConfiguration.defaultImageDigest)\n"))
        #expect(
            config.image
                == "docker.io/fiditenemininet/mlx-minions-toolchain@sha256:c1d5663f6fb1f2d828fbe74c48bd5a011e9cc93f6866ade99f4d8b350c782a9d"
        )
        #expect(config.pinnedDigest == AppleContainerConfiguration.defaultImageDigest)
        #expect(config.pullReference == config.image && config.localDigest == nil)
    }

    // D-028: only a reference that carries its digest is ever pulled; a local tag never is.
    @Test func onlyADigestReferenceIsPulled() throws {
        let digest = "sha256:" + String(repeating: "b", count: 64)
        let local = AppleContainerConfiguration(image: "tools:local", imageDigest: digest)
        #expect(local.pullReference == nil && local.pinnedDigest == digest)
        let pinned = AppleContainerConfiguration(image: "docker.io/x/y@" + digest)
        #expect(pinned.pullReference == "docker.io/x/y@" + digest && pinned.pinnedDigest == digest)
        #expect(
            ContainerArguments.imagePull("docker.io/x/y@" + digest)
                == ["image", "pull", "--progress", "none", "docker.io/x/y@" + digest]
        )
    }

    @Test func aLocalTagNeedsItsDigestAndAPinnedReferenceNeedsNone() throws {
        let digest = "sha256:" + String(repeating: "a", count: 64)
        try AppleContainerConfiguration(image: "tools:local", imageDigest: digest).validate()
        let pinned = AppleContainerConfiguration(image: "docker.io/x/y@" + digest)
        try pinned.validate()
        #expect(pinned.localDigest == nil && pinned.imageDescription == "docker.io/x/y@" + digest)
        for (image, pin) in [
            ("tools:local", nil), ("tools:local", "sha256:abc"), ("tools", digest), ("to ols:local", digest),
            ("tools:local", "md5:" + String(repeating: "a", count: 64)),
        ] as [(String, String?)] {
            #expect(throws: SandboxError.self, "\(image)") {
                try AppleContainerConfiguration(image: image, imageDigest: pin).validate()
            }
        }
        var odd = config
        odd.home = "/home/user"
        #expect(throws: SandboxError.self) { try odd.validate() }
    }

    @Test func theLocalDigestIsReadFromInspectOutputAndNothingElse() {
        let digest = "sha256:" + String(repeating: "b", count: 64)
        let good = Data(
            #"[{"configuration":{"descriptor":{"digest":"\#(digest)"},"name":"x"},"id":"b"}]"#.utf8
        )
        #expect(AppleContainerConfiguration.localDigest(fromInspectJSON: good) == digest)
        for bad in [
            "", "{}", "[]", #"[{"configuration":{"descriptor":{"digest":"latest"}}}]"#,
            #"[{"configuration":{"descriptor":{"digest":7}}}]"#, #"[{"id":"\#(digest)"}]"#,
        ] {
            #expect(AppleContainerConfiguration.localDigest(fromInspectJSON: Data(bad.utf8)) == nil, "\(bad)")
        }
    }

    @Test func limitsComeFromConfiguration() {
        var c = config
        c.limits = SandboxLimits(cpus: 4, memoryMiB: 512, processes: 32)
        let argv = ContainerArguments.create(name: "n", c)
        #expect(argv.adjacent("--cpus", "4") && argv.adjacent("--memory", "512M"))
        #expect(argv.adjacent("--ulimit", "nproc=32:32"))
    }

    @Test func execPassesTheCommandAsArgumentsAfterTheName() {
        let argv = ContainerArguments.exec(
            name: "box",
            user: "65532:65532",
            workingDirectory: "/tmp/workspace/src",
            argv: ["sh", "-c", "echo $HOME; rm -rf /", "--network", "-v"]
        )
        #expect(
            argv == [
                "exec", "--user", "65532:65532", "--workdir", "/tmp/workspace/src", "box",
                "sh", "-c", "echo $HOME; rm -rf /", "--network", "-v",
            ]
        )
        #expect(
            ContainerArguments.exec(name: "b", user: "1:1", workingDirectory: "/", argv: ["cat"], stdin: true)
                .starts(with: ["exec", "--interactive"])
        )
    }

    @Test func deleteAndListNeverTargetEverything() {
        let name = ContainerArguments.name(for: task)
        #expect(ContainerArguments.delete(name: name) == ["delete", "--force", name])
        // `--all` here only lists stopped containers too; it never removes anything.
        #expect(ContainerArguments.list == ["list", "--all", "--format", "json"])
    }

    @Test func onlyOurExactNamesParseAsTasks() {
        #expect(ContainerArguments.taskID(fromName: ContainerArguments.name(for: task)) == task)
        for other in [
            "minions-svc-5fad433fe4e3-tor", "mlx-minions-probe-1", "mlx-minions-task-",
            "mlx-minions-task-nope",
            "mlx-minions-task-0C1D2E3F-4A5B-4C6D-8E9F-A0B1C2D3E4F5", "x-mlx-minions-task-\(task.uuidString)",
            ContainerArguments.name(for: task) + "-extra",
        ] {
            #expect(ContainerArguments.taskID(fromName: other) == nil, "\(other)")
        }
    }

    @Test(arguments: [
        "docker.io/library/alpine:latest", "alpine", "alpine@sha256:abc",
        "-x@sha256:" + String(repeating: "a", count: 64),
        "alpine@sha256:" + String(repeating: "A", count: 64),
    ])
    func floatingOrMalformedImagesAreRefused(_ image: String) {
        let c = AppleContainerConfiguration(image: image, imageDigest: nil)
        #expect(throws: SandboxError.self) { try c.validate() }
    }

    @Test func rootUsersAndOddWorkspacesAreRefused() {
        for (user, root) in [
            ("0:0", "/tmp/workspace"), ("root", "/tmp/workspace"), ("65532:65532", "/home/x"),
            ("65532:65532", "/tmp/../etc"), ("65532:65532", "/tmp/"),
        ] {
            var c = config
            c.user = user
            c.workspaceRoot = root
            #expect(throws: SandboxError.self, "\(user) \(root)") { try c.validate() }
        }
    }

    @Test func listJSONIsParsedDefensively() throws {
        let json =
            #"[{"configuration":{"id":"mlx-minions-task-x"}},{"configuration":{"id":7}},{"status":{}}]"#
        #expect(
            try AppleContainerSandbox.containerNames(fromListJSON: Data(json.utf8)) == ["mlx-minions-task-x"]
        )
        #expect(throws: SandboxError.self) {
            try AppleContainerSandbox.containerNames(fromListJSON: Data("nope".utf8))
        }
    }

    @Test func findOutputIsValidatedAndCapped() {
        let raw = Data("./b.txt\0./src/a.swift\0/etc/passwd\0./../x\0./bad\nname\0./c\0./d".utf8)
        let all = AppleContainerTaskSandbox.listing(fromFindOutput: raw, cap: 10, complete: true)
        #expect(all.files.map(\.description) == ["b.txt", "c", "d", "src/a.swift"] && !all.truncated)
        let capped = AppleContainerTaskSandbox.listing(fromFindOutput: raw, cap: 2, complete: true)
        #expect(capped.files.count == 2 && capped.truncated)
        let cut = AppleContainerTaskSandbox.listing(fromFindOutput: raw, cap: 10, complete: false)
        #expect(!cut.files.map(\.description).contains("d") && cut.truncated)  // last record may be partial
    }
}

@Suite struct ProcessRunnerTests {
    @Test func outputIsCappedAndCounted() async throws {
        let out = try await ProcessRunner.run(
            URL(fileURLWithPath: "/bin/cat"),
            [],
            stdin: Data(repeating: 65, count: 300_000),
            timeout: .seconds(10),
            stdoutCap: 10,
            stderrCap: 10
        )
        #expect(out.status == 0 && out.stdout == Data(repeating: 65, count: 10) && out.stdoutBytes == 300_000)
        #expect(!out.timedOut)
    }

    @Test func aProcessPastItsDeadlineIsStopped() async throws {
        let out = try await ProcessRunner.run(
            URL(fileURLWithPath: "/bin/sleep"),
            ["30"],
            timeout: .milliseconds(300),
            stdoutCap: 10,
            stderrCap: 10
        )
        #expect(out.timedOut && out.duration < .seconds(5))
    }

    @Test func theEnvironmentIsNotInherited() async throws {
        let out = try await ProcessRunner.run(
            URL(fileURLWithPath: "/usr/bin/env"),
            [],
            timeout: .seconds(10),
            stdoutCap: 4096,
            stderrCap: 10
        )
        let names = String(decoding: out.stdout, as: UTF8.self).split(separator: "\n").map {
            $0.prefix { $0 != "=" }
        }
        #expect(Set(names).isSubset(of: ["PATH", "HOME"]))
    }
}

extension Array where Element == String {
    func adjacent(_ flag: String, _ value: String) -> Bool {
        zip(self, dropFirst()).contains { $0 == flag && $1 == value }
    }
}
