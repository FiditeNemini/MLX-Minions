import Foundation
import MinionsCore
import MinionsEngine

/// Proves the sandbox guarantees (ST-001) on the real runtime: offline, no host folders, sockets
/// or environment, timeouts, output caps, file transfer and cleanup. Used by
/// `minions-mlx check-sandbox` and the opt-in live tests. Creates two sandboxes and removes both.
public enum SandboxSelfCheck {
    public struct Check: Sendable {
        public var name: String
        public var passed: Bool
        public var detail: String
    }

    /// Runs every check, reporting each as it finishes; true when all passed.
    public static func run(
        _ runtime: AppleContainerSandbox,
        note: @Sendable (String) -> Void = { _ in },
        report: @Sendable (Check) -> Void
    ) async -> Bool {
        var allPassed = true
        func check(_ name: String, _ passed: Bool, _ detail: String = "") {
            allPassed = allPassed && passed
            report(Check(name: name, passed: passed, detail: detail))
        }

        let availability = await runtime.availability()
        guard case .available(let version) = availability else {
            if case .unavailable(let reason) = availability { check("runtime available", false, reason) }
            return false
        }
        check("runtime available", true, "container \(version)")

        let task = UUID()
        let name = ContainerArguments.name(for: task)
        let box: any TaskSandbox
        do {
            note("starting sandbox \(name) (boots a VM)")
            let clock = ContinuousClock()
            let start = clock.now
            box = try await runtime.create(taskID: task)
            check("sandbox created", true, "\(name) in \(seconds(clock.now - start))")
        } catch {
            check("sandbox created", false, error.localizedDescription)
            return false
        }

        let marker = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-minions-check-\(UUID().uuidString)")
        let markerName = "marker-\(UUID().uuidString)"
        do {
            try await runChecks(
                box,
                runtime: runtime,
                marker: marker,
                markerName: markerName,
                note: note,
                check
            )
        } catch {
            check("checks ran to the end", false, error.localizedDescription)
        }
        try? FileManager.default.removeItem(at: marker)

        do {
            try await box.destroy()
            let gone =
                try await AppleContainerSandbox.call(
                    try cli(),
                    ContainerArguments.inspect(name: name)
                ).status != 0
            check("destroyed sandbox is gone", gone, gone ? "" : "\(name) still exists")
        } catch {
            check("destroyed sandbox is gone", false, error.localizedDescription)
        }
        return allPassed
    }

    private static func runChecks(
        _ box: any TaskSandbox,
        runtime: AppleContainerSandbox,
        marker: URL,
        markerName: String,
        note: @Sendable (String) -> Void,
        _ check: (String, Bool, String) -> Void
    ) async throws {
        func run(_ argv: [String], timeout: Duration? = nil, cap: Int? = nil) async throws -> SandboxResult {
            try await box.run(SandboxCommand(argv: argv, timeout: timeout, outputCap: cap))
        }

        let uid = try await run(["id", "-u"])
        check("runs as non-root", uid.succeeded && uid.stdout.trimmed != "0", "uid \(uid.stdout.trimmed)")

        // Offline.
        let interfaces = try await run(["ls", "/sys/class/net"])
        check(
            "no network interface but loopback",
            interfaces.succeeded && interfaces.stdout.trimmed == "lo",
            interfaces.stdout.trimmed.replacingOccurrences(of: "\n", with: " ")
        )
        let http = try await run(
            ["wget", "-T", "5", "-q", "-O", "-", "http://1.1.1.1/"],
            timeout: .seconds(20)
        )
        check("network request fails", http.exitCode != 0 && !http.timedOut, firstLine(http.stderr))
        let dns = try await run(["nslookup", "apple.com"], timeout: .seconds(30))
        check(
            "DNS lookup fails",
            dns.exitCode != 0 && !dns.stdout.contains("Address: 1"),
            firstLine(dns.stderr + dns.stdout)
        )

        // Nothing of the host inside.
        let config = try await inspect(ContainerArguments.name(for: box.taskID))
        check(
            "runtime reports no host mounts and no networks",
            config.mountTypes.allSatisfy { $0 == "tmpfs" } && config.networks == 0,
            "mounts: \(config.mountTypes.joined(separator: ",").ifEmpty("none")), networks: \(config.networks)"
        )
        let mounts = try await run(["cat", "/proc/mounts"])
        let types = Set(
            mounts.stdout.split(separator: "\n").compactMap { $0.split(separator: " ").dropFirst(2).first }
                .map(String.init)
        )
        let allowed: Set<String> = [
            "ext4", "proc", "sysfs", "devtmpfs", "tmpfs", "mqueue", "devpts", "cgroup2",
        ]
        check(
            "mount table has no host shares",
            mounts.succeeded && types.isSubset(of: allowed),
            types.sorted().joined(separator: ",")
        )
        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: true)
        try Data("host".utf8).write(to: marker.appendingPathComponent(markerName))
        note("searching the sandbox for a host marker file")
        let found = try await run(
            ["find", "/", "-path", "/proc", "-prune", "-o", "-name", markerName, "-print"],
            timeout: .seconds(60)
        )
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let homeVisible = try await run(["ls", "-d", home, marker.path])
        check(
            "host marker file and folders not visible",
            !found.timedOut && found.stdout.trimmed.isEmpty && homeVisible.exitCode != 0,
            "find: \(found.stdout.trimmed.ifEmpty("nothing"))"
        )
        let sockets = try await run(
            [
                "find", "/", "-path", "/proc", "-prune", "-o", "-path", "/sys", "-prune", "-o", "-type", "s",
                "-print",
            ],
            timeout: .seconds(60)
        )
        let known = try await run(
            ["ls", "/var/run/docker.sock", "/run/docker.sock", "/var/run/container", "/run/container"]
        )
        check(
            "no container or docker socket",
            sockets.stdout.trimmed.isEmpty && known.exitCode != 0,
            sockets.stdout.trimmed.ifEmpty("no sockets")
        )
        // The VM's own channel to the host. Every host port below 65536 and a fixed spread above
        // it (vsock ports are 32-bit) on the host (CID 2), the hypervisor (0) and local (1);
        // about 6 s. A connection is a finding to report, not a flake.
        note("trying every vsock port on the host")
        let vsock = try await run(["python3", "-c", vsockProbe], timeout: .seconds(90))
        check(
            "no vsock connection to the host",
            vsock.exitCode == 0 && !vsock.timedOut,
            (vsock.stdout + vsock.stderr).trimmed.replacingOccurrences(of: "\n", with: " ")
        )
        let env = try await run(["env"])
        check("host environment not passed", env.succeeded && !env.stdout.contains(home), "")

        // Limits.
        note("running a command past a 2 s timeout")
        let slow = try await run(["sleep", "30"], timeout: .seconds(2))
        let after = try await run(["ps", "-o", "args"])
        check(
            "command stopped at the timeout",
            slow.timedOut && slow.exitCode == nil && slow.duration < .seconds(5)
                && !after.stdout.contains("sleep 30"),
            "after \(seconds(slow.duration))"
        )
        let usable = try await run(["true"])
        check(
            "sandbox usable after the timeout",
            usable.succeeded,
            slow.sandboxReset ? "replaced with a fresh sandbox" : "same sandbox"
        )
        let flood = try await run(["seq", "1", "200000"], cap: 4096)
        check(
            "output over the cap is cut and flagged",
            flood.succeeded && flood.stdoutTruncated && flood.stdout.utf8.count == 4096,
            "kept 4096 bytes"
        )
        let exit = try await run(["sh", "-c", "exit 7"])
        check("exit code returned", exit.exitCode == 7, "")

        // Files in and out.
        var bytes = Data(count: 200_000)
        for i in bytes.indices { bytes[i] = UInt8(truncatingIfNeeded: i &* 31 &+ i >> 8) }
        let path = try SandboxPath("dir/sub/data.bin")
        try await box.writeFile(path, contents: bytes)
        let back = try await box.readFile(path, maxBytes: nil)
        let listing = try await box.listFiles()
        check(
            "file written in reads back identically",
            back == bytes && listing.files.contains(path),
            "\(bytes.count) bytes"
        )
        var tooLarge = false
        do { _ = try await box.readFile(path, maxBytes: 1000) } catch SandboxError.fileTooLarge {
            tooLarge = true
        }
        check("file over the read cap refused", tooLarge, "")

        // Leftovers: a second sandbox is removed, the active one kept.
        note("starting a second sandbox to test leftover cleanup")
        let other = try await runtime.create(taskID: UUID())
        let removed = (try? await runtime.removeLeftovers(keeping: [box.taskID])) ?? []
        try? await other.destroy()  // already gone if the cleanup worked
        let stillThere = try await run(["true"])
        check(
            "leftover removed, active sandbox kept",
            // Only task sandboxes count here: a dead process's managed SearXNG may go too (D-033).
            removed.filter { ContainerArguments.taskID(fromName: $0) != nil }
                == [ContainerArguments.name(for: other.taskID)] && stillThere.succeeded,
            "removed \(removed.joined(separator: ", ").ifEmpty("nothing"))"
        )
    }

    /// Exits 0 only when /dev/vsock cannot be opened and no connect succeeds; otherwise prints
    /// what opened or connected and exits non-zero. Passed as an argument, never through a shell.
    static let vsockProbe = """
        import errno, os, socket, sys
        def name(e): return errno.errorcode.get(e.errno, str(e))
        found = []
        try:
            os.close(os.open("/dev/vsock", os.O_RDWR)); found.append("/dev/vsock opened")
        except OSError as e:
            dev = name(e)
        high = [65536, 66560, 1 << 20, 1 << 24, 0x7FFFFFFF, 0x80000000, 0xFFFFFFFE]
        targets = [(2, p) for p in list(range(1, 65536)) + high] + [(0, 1024), (1, 1024)]
        for cid, port in targets:
            s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
            s.settimeout(1)
            try:
                s.connect((cid, port)); found.append("connected to cid %d port %d" % (cid, port))
            except OSError:
                pass
            finally:
                s.close()
        if found:
            print("; ".join(found)); sys.exit(3)
        print("/dev/vsock %s; %d connects refused" % (dev, len(targets)))
        """

    private struct Inspected {
        var mountTypes: [String]
        var networks: Int
    }

    /// The container's own record: its mounts' types and attached networks.
    private static func inspect(_ name: String) async throws -> Inspected {
        let out = try await AppleContainerSandbox.call(try cli(), ContainerArguments.inspect(name: name))
        guard let array = try? JSONSerialization.jsonObject(with: out.stdout) as? [[String: Any]],
            let first = array.first, let configuration = first["configuration"] as? [String: Any]
        else { throw SandboxError.runtimeFailed("unexpected inspect output") }
        let mounts = (configuration["mounts"] as? [[String: Any]]) ?? []
        let types = mounts.map { (($0["type"] as? [String: Any])?.keys.first) ?? "unknown" }
        let networks = (configuration["networks"] as? [Any])?.count ?? -1
        return Inspected(mountTypes: types, networks: networks)
    }

    private static func cli() throws -> URL {
        guard let cli = AppleContainerSandbox.locateCLI() else {
            throw MinionsError.sandboxUnavailable("Apple Container isn't installed.")
        }
        return cli
    }

    private static func firstLine(_ text: String) -> String {
        String(text.split(separator: "\n").first ?? "").trimmed
    }

    private static func seconds(_ d: Duration) -> String {
        String(format: "%.1f s", Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18)
    }
}

extension String {
    fileprivate var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    fileprivate func ifEmpty(_ other: String) -> String { isEmpty ? other : self }
}

extension Substring {
    fileprivate var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
