import Foundation
import MinionsEngine

/// Trusted configuration for Apple Container sandboxes. Nothing here comes from the model.
public struct AppleContainerConfiguration: Sendable, Equatable {
    /// Every container this app creates for a task is named this plus the task id; cleanup only
    /// ever touches names with this prefix.
    public static let namePrefix = "mlx-minions-task-"
    /// The label holding the id of the process that started a task's container, so launch cleanup
    /// in another process (the app, a CLI run) leaves it alone while that process lives (D-143).
    public static let ownerLabel = "com.willdee.minions.owner-pid"

    /// Where the CLI is looked for, in order. Absolute paths only; never `PATH` or a shell.
    public static let cliSearchPaths = ["/usr/local/bin/container", "/opt/homebrew/bin/container"]

    /// The hardened toolchain image (ST-003, D-023): Python 3, Node.js, npm, Git and BusyBox on
    /// the hardened Alpine base, non-root 65532, built from `sandbox/Toolchain.Dockerfile`, scanned,
    /// and published (D-026). The default names it by digest (D-028), so the image used is exactly
    /// the scanned build, and a Mac without it pulls that digest and nothing else. The values
    /// match `sandbox/toolchain-image.txt`.
    public static let defaultRepository = "docker.io/fiditenemininet/mlx-minions-toolchain"
    public static let defaultImageDigest =
        "sha256:c1d5663f6fb1f2d828fbe74c48bd5a011e9cc93f6866ade99f4d8b350c782a9d"
    public static let defaultImage = defaultRepository + "@" + defaultImageDigest

    /// The image: either pinned in the reference (`name@sha256:<64 hex>`), or a local `name:tag`
    /// with `imageDigest` set. A floating reference with no digest is refused.
    public var image: String
    /// For a local `name:tag` image: the digest the image on this Mac must have. A rebuilt image
    /// has another digest and is refused until it has been scanned and pinned here.
    public var imageDigest: String?
    /// HOME inside the sandbox: on its private tmpfs, since the root is read-only (npm and git
    /// write there). A fixed value from this configuration; nothing of the host's environment is
    /// passed.
    public var home: String
    /// `uid:gid` the container and every command run as.
    public var user: String
    /// The workspace inside the container (on its private tmpfs).
    public var workspaceRoot: String
    /// The container's first process, which only keeps it alive (PID 1, so `kill -1` spares it).
    public var keepAlive: [String]
    public var limits: SandboxLimits

    public init(
        image: String = Self.defaultImage,
        imageDigest: String? = Self.defaultImageDigest,
        home: String = "/tmp",
        user: String = "65532:65532",
        workspaceRoot: String = "/tmp/workspace",
        keepAlive: [String] = ["/bin/sleep", "infinity"],
        limits: SandboxLimits = .default
    ) {
        self.image = image
        // A reference that carries its own digest needs no second one.
        self.imageDigest = image.contains("@") ? nil : imageDigest
        self.home = home
        self.user = user
        self.workspaceRoot = workspaceRoot
        self.keepAlive = keepAlive
        self.limits = limits
    }

    public func validate() throws(SandboxError) {
        try limits.validate()
        let parts = image.split(separator: "@", omittingEmptySubsequences: false)
        let name = parts.first.map(String.init) ?? ""
        let unpinned = SandboxError.invalidConfiguration(
            "the sandbox image must be pinned by digest (name@sha256:…, or a local name:tag with its digest)"
        )
        guard !name.isEmpty, !name.hasPrefix("-"),
            !name.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F })
        else { throw unpinned }
        switch parts.count {
        case 2: guard Self.isDigest(String(parts[1])) else { throw unpinned }
        case 1: guard let localDigest, Self.isDigest(localDigest), name.contains(":") else { throw unpinned }
        default: throw unpinned
        }
        guard
            home == "/tmp"
                || (home.hasPrefix("/tmp/") && (try? SandboxPath(String(home.dropFirst(5)))) != nil)
        else { throw .invalidConfiguration("the sandbox HOME must be /tmp or a folder under it") }
        let ids = user.split(separator: ":", omittingEmptySubsequences: false)
        guard ids.count == 2, ids.allSatisfy({ UInt32($0).map { $0 > 0 } ?? false }) else {
            throw .invalidConfiguration("the sandbox user must be a non-root uid:gid")
        }
        guard workspaceRoot.hasPrefix("/tmp/"),
            let relative = try? SandboxPath(String(workspaceRoot.dropFirst(5))), !relative.isRoot,
            relative.absolute(under: "/tmp") == workspaceRoot
        else {
            throw .invalidConfiguration("the workspace must be a folder under /tmp")
        }
        guard let program = keepAlive.first, program.hasPrefix("/") else {
            throw .invalidConfiguration("the keep-alive command must start with an absolute path")
        }
    }
}

extension AppleContainerConfiguration {
    /// `sha256:` and 64 lowercase hex digits.
    static func isDigest(_ text: String) -> Bool {
        text.hasPrefix("sha256:") && text.dropFirst(7).count == 64
            && text.dropFirst(7).allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    /// The digest a local `name:tag` image must have; nil for a reference that carries its own.
    var localDigest: String? { image.contains("@") ? nil : imageDigest }

    /// The digest the image used must have, whichever way it is named.
    var pinnedDigest: String? {
        guard let at = image.lastIndex(of: "@") else { return imageDigest }
        return String(image[image.index(after: at)...])
    }

    /// What may be pulled when the image is not on this Mac (D-028): only a reference that
    /// carries its digest. A local `name:tag` is never pulled.
    var pullReference: String? { image.contains("@") ? image : nil }

    /// The image named with its pin, for messages and logs.
    public var imageDescription: String { localDigest.map { "\(image) (\($0))" } ?? image }

    /// What to tell the user when the image is not on this Mac.
    var imageMissingHint: String {
        localDigest == nil
            ? "pull it with `container image pull \(image)`"
            : "build it as described in sandbox/README.md"
    }

    /// The digest of a local image from `container image inspect` output. Untrusted: type-checked.
    static func localDigest(fromInspectJSON data: Data) -> String? {
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
            let configuration = array.first?["configuration"] as? [String: Any],
            let descriptor = configuration["descriptor"] as? [String: Any],
            let digest = descriptor["digest"] as? String, isDigest(digest)
        else { return nil }
        return digest
    }
}

/// The `container` CLI argument arrays. Pure functions of trusted configuration, so they are unit
/// tested: no mount, volume, socket or publish flag is ever produced, and networking is off.
public enum ContainerArguments {
    public static func name(for taskID: UUID) -> String {
        AppleContainerConfiguration.namePrefix + taskID.uuidString.lowercased()
    }

    /// The task id in one of our container names, or nil for anything that isn't exactly ours.
    public static func taskID(fromName name: String) -> UUID? {
        guard name.hasPrefix(AppleContainerConfiguration.namePrefix) else { return nil }
        let suffix = name.dropFirst(AppleContainerConfiguration.namePrefix.count)
        guard suffix.count == 36, suffix == suffix.lowercased() else { return nil }
        return UUID(uuidString: String(suffix))
    }

    /// Start the task's container, detached. Offline: `--network none` attaches no interface but
    /// loopback, and `--no-dns` writes no resolver. Read-only root with a private tmpfs at /tmp
    /// (memory inside the VM, not a host folder); all capabilities dropped; non-root. The
    /// environment is fixed values only: HOME on that tmpfs, and `npm_config_fetch_retries=0`
    /// (offline, npm's default retries take about 86 s to fail, past a 60 s command timeout, so
    /// the agent saw only timeouts; with none it fails in about 5 s with the real network error).
    /// The owner label is metadata on the host side only; the sandbox can't see or change it.
    public static func create(
        name: String,
        _ c: AppleContainerConfiguration,
        ownerProcessID: Int32 = ProcessInfo.processInfo.processIdentifier
    ) -> [String] {
        [
            "run", "--detach", "--progress", "none",
            "--name", name,
            "--label", "\(AppleContainerConfiguration.ownerLabel)=\(ownerProcessID)",
            "--network", "none", "--no-dns",
            "--read-only", "--tmpfs", "/tmp",
            "--cap-drop", "ALL",
            "--user", c.user,
            "--cpus", String(c.limits.cpus),
            "--memory", "\(c.limits.memoryMiB)M",
            "--ulimit", "nproc=\(c.limits.processes):\(c.limits.processes)",
            "--workdir", "/tmp",
            "--env", "HOME=\(c.home)",
            "--env", "npm_config_fetch_retries=0",
            "--entrypoint", c.keepAlive[0],
            c.image,
        ] + c.keepAlive.dropFirst()
    }

    /// Run `argv` in the container. Everything after the container name is passed through as the
    /// process's arguments (the CLI parses no options there); `-i` only when stdin carries data.
    public static func exec(
        name: String,
        user: String,
        workingDirectory: String,
        argv: [String],
        stdin: Bool = false
    ) -> [String] {
        ["exec"] + (stdin ? ["--interactive"] : []) + ["--user", user, "--workdir", workingDirectory, name]
            + argv
    }

    public static func delete(name: String) -> [String] { ["delete", "--force", name] }

    public static func inspect(name: String) -> [String] { ["inspect", name] }

    public static let list = ["list", "--all", "--format", "json"]

    public static let status = ["system", "status", "--format", "json"]

    public static func imageInspect(_ image: String) -> [String] { ["image", "inspect", image] }

    /// Pull one image by its full reference (the caller passes only a digest reference).
    public static func imagePull(_ reference: String) -> [String] {
        ["image", "pull", "--progress", "none", reference]
    }
}
