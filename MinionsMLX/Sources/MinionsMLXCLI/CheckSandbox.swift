import ArgumentParser
import Foundation
import MinionsContainer
import MinionsEngine

/// Proves the sandbox guarantees (ST-001) on the real Apple Container runtime: offline, no host
/// mounts, sockets or environment, timeout, output cap, file round trip, leftover cleanup and
/// removal. One line per check; exits non-zero if any fails. Creates and removes only
/// `mlx-minions-task-*` containers.
struct CheckSandbox: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "check-sandbox",
        abstract: "Check the offline sandbox guarantees on Apple Container."
    )

    @Option(help: "Sandbox image, pinned by digest: name@sha256:… (default: the configured toolchain image).")
    var image: String?

    @Flag(help: "Show progress notes on stderr.")
    var verbose = false

    func run() async throws {
        let config = image.map { AppleContainerConfiguration(image: $0) } ?? AppleContainerConfiguration()
        do { try config.validate() } catch {
            throw ValidationError(error.localizedDescription)
        }
        let verbose = verbose
        FileHandle.standardError.write(Data("checking sandbox with \(config.imageDescription)\n".utf8))
        let passed = await SandboxSelfCheck.run(
            AppleContainerSandbox(configuration: config),
            note: { text in if verbose { FileHandle.standardError.write(Data("  … \(text)\n".utf8)) } },
            report: { check in
                print(
                    "\(check.passed ? "ok  " : "FAIL") \(check.name)\(check.detail.isEmpty ? "" : " — \(check.detail)")"
                )
            }
        )
        if !passed { throw ExitCode.failure }
    }
}
