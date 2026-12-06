import Foundation
import MinionsCore

// p8-image-health (OP-002, D-049): with no service containers, Minions' "Local services" panel
// becomes sandbox image health. At launch and then every few minutes while no task runs, the app
// checks the container service, the pinned toolchain image (by digest) and every published
// toolset image. It heals what is safe to heal on its own: a missing pinned toolchain image is
// pulled by its digest (D-028), so the first sandbox task doesn't wait for it — this is also how
// a newly pinned image (after an app update) arrives ahead of use. Failed pulls back off.
// Nothing else is changed: the container service is the user's to start, a missing toolset image
// needs the user's Approve Build again, and nothing is deleted.

/// How one image stands on this Mac.
public enum ImageCondition: String, Codable, Sendable, Equatable {
    case ready
    case missing
    /// Present under that name but not the pinned build.
    case wrongBuild = "wrong_build"
    /// Couldn't be checked (the service isn't running).
    case unknown
}

/// A runtime that can check and fetch its images (Apple Container). The stub has none.
public protocol SandboxImageMaintenance: Sendable {
    /// The pinned toolchain image.
    var defaultImage: SandboxImage { get }
    func condition(of image: SandboxImage) async -> ImageCondition
    /// Pulls the pinned toolchain image by its digest (D-028); throws with what went wrong.
    func pullDefaultImage() async throws
}

public struct ImageHealth: Sendable, Equatable, Identifiable {
    /// "Toolchain", or the toolset's name.
    public var name: String
    public var image: SandboxImage
    public var condition: ImageCondition
    public var isToolset: Bool

    public var id: String { name }

    public init(name: String, image: SandboxImage, condition: ImageCondition, isToolset: Bool) {
        self.name = name
        self.image = image
        self.condition = condition
        self.isToolset = isToolset
    }
}

public struct SandboxHealthReport: Sendable, Equatable {
    public var service: SandboxAvailability
    public var images: [ImageHealth]
    public var checkedAt: Date
    /// The last repair tried, and how it went (for the panel).
    public var lastRepair: String?
    /// When the next pull may be tried after a failure.
    public var retryAfter: Date?

    public var isHealthy: Bool {
        if case .available = service { return images.allSatisfy { $0.condition == .ready } }
        return false
    }
}

public actor ImageHealthMonitor {
    /// Between checks while idle.
    public static let interval: TimeInterval = 10 * 60
    /// Back-off after failed pulls: 2, 4, 8, 16, then 30 minutes.
    static func backOff(failures: Int) -> TimeInterval {
        min(30, 2 * pow(2, Double(max(0, failures - 1)))) * 60
    }

    let runtime: any SandboxRuntime
    let toolsets: any ToolsetStore
    let audit: any AuditLog
    let isIdle: @Sendable () async -> Bool
    let now: @Sendable () -> Date

    public private(set) var latest: SandboxHealthReport?
    private var failures = 0
    private var retryAfter: Date?
    private var lastRepair: String?
    private var healing = false

    public init(
        runtime: any SandboxRuntime,
        toolsets: any ToolsetStore,
        audit: any AuditLog,
        isIdle: @escaping @Sendable () async -> Bool,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.runtime = runtime
        self.toolsets = toolsets
        self.audit = audit
        self.isIdle = isIdle
        self.now = now
    }

    /// Looks, changes nothing.
    public func check() async -> SandboxHealthReport {
        let service = await runtime.availability()
        var images: [ImageHealth] = []
        if let maintenance = runtime as? any SandboxImageMaintenance {
            let running: Bool = if case .available = service { true } else { false }
            func condition(_ image: SandboxImage) async -> ImageCondition {
                running ? await maintenance.condition(of: image) : .unknown
            }
            images.append(
                ImageHealth(
                    name: "Toolchain",
                    image: maintenance.defaultImage,
                    condition: await condition(maintenance.defaultImage),
                    isToolset: false
                )
            )
            let published = ((try? await toolsets.all()) ?? []).filter { $0.state == .published }
            for record in published.sorted(by: { $0.name < $1.name }) {
                guard let image = record.sandboxImage else { continue }
                images.append(
                    ImageHealth(
                        name: record.name,
                        image: image,
                        condition: await condition(image),
                        isToolset: true
                    )
                )
            }
        }
        let report = SandboxHealthReport(
            service: service,
            images: images,
            checkedAt: now(),
            lastRepair: lastRepair,
            retryAfter: retryAfter
        )
        latest = report
        return report
    }

    /// Checks, and when no task is running pulls a missing pinned toolchain image (unless a
    /// failed pull is still backing off). `force` (the user's Check Now) skips the back-off but
    /// still waits for idle.
    @discardableResult
    public func heal(force: Bool = false) async -> SandboxHealthReport {
        let report = await check()
        guard !healing, let maintenance = runtime as? any SandboxImageMaintenance,
            let toolchain = report.images.first(where: { !$0.isToolset }), toolchain.condition == .missing
        else { return report }
        if !force, let retryAfter, now() < retryAfter { return report }
        guard await isIdle() else { return report }
        healing = true
        defer { healing = false }
        let digest = AuditValue.string(maintenance.defaultImage.digest)
        do {
            try await maintenance.pullDefaultImage()
            failures = 0
            retryAfter = nil
            lastRepair = "Downloaded the pinned toolchain image."
            _ = try? await audit.append(
                AuditDraft(
                    actor: .system,
                    action: .imageRepaired,
                    detail: try AuditDetail(["digest": digest])
                )
            )
        } catch {
            failures += 1
            retryAfter = now().addingTimeInterval(Self.backOff(failures: failures))
            lastRepair =
                "Couldn't download the toolchain image: \(String(error.localizedDescription.prefix(200)))"
            _ = try? await audit.append(
                AuditDraft(
                    actor: .system,
                    action: .imageRepaired,
                    outcome: .error,
                    detail: try AuditDetail(["digest": digest])
                )
            )
        }
        return await check()
    }

    /// For a periodic loop: heals when the last check is older than `interval` (or never ran).
    @discardableResult
    public func tick() async -> SandboxHealthReport? {
        if let latest, now().timeIntervalSince(latest.checkedAt) < Self.interval { return nil }
        return await heal()
    }
}
