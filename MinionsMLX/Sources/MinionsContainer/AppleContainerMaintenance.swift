import Foundation
import MinionsCore
import MinionsEngine

// p8-image-health (OP-002, D-049): checks images on this Mac by digest, and pulls the pinned
// toolchain image the way a first sandbox task would (D-028: by its digest reference only).
extension AppleContainerSandbox: SandboxImageMaintenance {
    public var defaultImage: SandboxImage {
        SandboxImage(reference: configuration.image, digest: configuration.pinnedDigest ?? "")
    }

    public func condition(of image: SandboxImage) async -> ImageCondition {
        guard let cli = Self.locateCLI(),
            let inspected = try? await Self.call(
                cli,
                ContainerArguments.imageInspect(image.reference),
                stdoutCap: 4 << 20
            )
        else { return .unknown }
        guard inspected.status == 0 else { return .missing }
        return AppleContainerConfiguration.localDigest(fromInspectJSON: inspected.stdout) == image.digest
            ? .ready : .wrongBuild
    }

    public func pullDefaultImage() async throws {
        guard let cli = Self.locateCLI() else {
            throw MinionsError.sandboxUnavailable("Apple Container isn't installed.")
        }
        guard let reference = configuration.pullReference else {
            throw MinionsError.sandboxUnavailable(
                "the sandbox image is a local build (\(configuration.image)); \(configuration.imageMissingHint)."
            )
        }
        log.info("image health: downloading \(reference, privacy: .public)")
        let pulled = try await Self.call(
            cli,
            ContainerArguments.imagePull(reference),
            timeout: Self.pullTimeout
        )
        guard pulled.status == 0, !pulled.timedOut else {
            throw MinionsError.sandboxUnavailable(
                pulled.timedOut ? "the download timed out." : SandboxOutput.message(pulled.stderr)
            )
        }
        guard await condition(of: defaultImage) == .ready else {
            throw MinionsError.sandboxUnavailable("the downloaded image is not the pinned build.")
        }
    }
}
