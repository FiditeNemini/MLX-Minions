import ArgumentParser
import Foundation
import MinionsContainer
import MinionsCore
import MinionsEngine
import MinionsStore

/// p8-image-health (OP-002): the Settings ▸ Sandbox ▸ Images check from the command line.
struct ImageHealthCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "image-health",
        abstract:
            "Check the sandbox images (pinned toolchain, published toolsets); --heal pulls a missing toolchain image."
    )

    @Option(help: "Data folder whose published toolsets to check (default: none).")
    var data: String?

    @Flag(help: "Pull the pinned toolchain image by digest if it is missing (as the app does when idle).")
    var heal = false

    func run() async throws {
        let stores = try data.map(TaskConsole.stores(in:)) ?? MinionsStores.inMemory()
        let monitor = ImageHealthMonitor(
            runtime: AppleContainerSandbox(),
            toolsets: stores.toolsets,
            audit: stores.audit,
            isIdle: { true }
        )
        let report = heal ? await monitor.heal(force: true) : await monitor.check()
        switch report.service {
        case .available(let version): print("service: running (container \(version))")
        case .unavailable(let reason): print("service: \(reason)")
        }
        for image in report.images {
            print(
                "\(image.isToolset ? "toolset " : "")\(image.name): \(image.condition.rawValue) (\(image.image.digest))"
            )
        }
        if let repair = report.lastRepair { print("repair: \(repair)") }
        if !report.isHealthy { throw ExitCode(1) }
    }
}
