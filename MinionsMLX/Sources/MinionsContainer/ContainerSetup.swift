import Foundation
import MinionsCore
import MinionsEngine

/// How far Apple Container is set up, first missing piece first: for the first-run checklist
/// (OP-001). Reading it never downloads or starts anything.
public enum ContainerSetupStep: Sendable, Equatable {
    case notInstalled
    case serviceStopped(version: String)
    case imageMissing(version: String)
    case ready(version: String)
}

extension AppleContainerSandbox {
    /// Time allowed for `container system start` (the first start downloads Apple's kernel).
    static let serviceStartTimeout: Duration = .seconds(600)

    public func setupStep() async -> ContainerSetupStep {
        guard let cli = Self.locateCLI() else { return .notInstalled }
        let version =
            (try? await Self.call(cli, ["--version"])).flatMap { output in
                output.status == 0
                    ? String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(
                        in: .whitespacesAndNewlines
                    )
                    : nil
            }
            .map { Self.shortVersion($0) } ?? "?"
        guard let status = try? await Self.call(cli, ContainerArguments.status),
            status.status == 0,
            let json = (try? JSONSerialization.jsonObject(with: status.stdout)) as? [String: Any],
            json["status"] as? String == "running"
        else { return .serviceStopped(version: version) }
        guard
            let inspected = try? await Self.call(
                cli,
                ContainerArguments.imageInspect(configuration.image),
                stdoutCap: 4 << 20
            ),
            inspected.status == 0
        else { return .imageMissing(version: version) }
        if let pinned = configuration.pinnedDigest,
            AppleContainerConfiguration.localDigest(fromInspectJSON: inspected.stdout) != pinned
        {
            return .imageMissing(version: version)
        }
        return .ready(version: version)
    }

    /// `container system start`, installing Apple's default kernel without a prompt (the user
    /// pressed the button that says so). Throws with the CLI's message if it fails.
    public static func startService() async throws {
        guard let cli = locateCLI() else {
            throw MinionsError.sandboxUnavailable("Apple Container isn't installed.")
        }
        log.info("starting the container service (the first start downloads Apple's kernel)")
        let output = try await call(
            cli,
            ["system", "start", "--enable-kernel-install"],
            timeout: serviceStartTimeout
        )
        guard output.status == 0, !output.timedOut else {
            throw MinionsError.sandboxUnavailable(
                output.timedOut
                    ? "the container service didn't start within 10 minutes."
                    : "the container service didn't start: \(SandboxOutput.message(output.stderr))."
            )
        }
    }

    /// "container CLI version 0.6.0 (build: …)" → "0.6.0"; anything else is kept, cut short.
    static func shortVersion(_ text: String) -> String {
        let words = text.split(separator: " ")
        if let index = words.firstIndex(of: "version"), index + 1 < words.count {
            return String(words[index + 1].prefix(40))
        }
        return String(text.prefix(40))
    }
}
