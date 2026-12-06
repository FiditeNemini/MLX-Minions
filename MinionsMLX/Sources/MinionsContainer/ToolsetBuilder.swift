import Foundation
import MinionsCore
import MinionsEngine
import os

/// Builds an approved toolset into a sandbox image (toolsets, D-043), only when the user presses
/// Approve Build. The image is the pinned hardened toolchain image (by digest) plus the toolset's
/// files at `/opt/minions/toolsets/<name>/` and the MCP server at `/opt/minions/mcp/server.py`;
/// nothing else changes (same user, same read-only root at run time). After the build the image
/// is saved to a temporary archive and scanned with Trivy; the digest and the scan are recorded.
/// Nothing is pushed anywhere.
public struct ToolsetBuilder: Sendable {
    public static let buildTimeout: Duration = .seconds(15 * 60)
    public static let scanTimeout: Duration = .seconds(10 * 60)
    static let trivyPaths = ["/opt/homebrew/bin/trivy", "/usr/local/bin/trivy"]

    let base: String
    private static let log = Logger(subsystem: "com.willdee.minions", category: "toolsets")

    public init(base: String = AppleContainerConfiguration.defaultImage) { self.base = base }

    public struct Built: Sendable {
        public var image: String
        public var digest: String
        public var scan: ToolsetScan
        public var log: String
    }

    public enum Failure: Error, LocalizedError, Sendable {
        case unavailable(String)
        case build(String)

        public var errorDescription: String? {
            switch self {
            case .unavailable(let why): why
            case .build(let log): "The build failed. " + String(log.suffix(2000))
            }
        }
    }

    /// The local tag a toolset version is built under.
    public static func tag(_ record: ToolsetRecord) -> String {
        "mlx-minions-toolset-\(record.name):\(record.version)"
    }

    /// The Containerfile: the pinned base by digest, then only COPY and LABEL.
    public func containerfile(_ record: ToolsetRecord) -> String {
        """
        # Built by MLX-Minions after the user approved toolset \(record.name) \(record.version).
        FROM \(base)
        COPY toolset/ \(ToolsetMCPServer.toolsetsRoot)/\(record.name)/
        COPY mcp/server.py \(ToolsetMCPServer.path)
        LABEL dev.minions.toolset="\(record.name)" dev.minions.toolset.version="\(record.version)"

        """
    }

    /// Writes the build context: Containerfile, toolset/ (only allowed relative paths), mcp/.
    func writeContext(_ record: ToolsetRecord, to folder: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: folder.appendingPathComponent("toolset"),
            withIntermediateDirectories: true
        )
        try fm.createDirectory(at: folder.appendingPathComponent("mcp"), withIntermediateDirectories: true)
        try Data(containerfile(record).utf8).write(to: folder.appendingPathComponent("Containerfile"))
        try Data(ToolsetMCPServer.python.utf8).write(to: folder.appendingPathComponent("mcp/server.py"))
        for (path, text) in record.files {
            guard WorkspaceCopy.isAllowed(path) else {
                throw Failure.build("\(path) is not a plain relative path.")
            }
            let url = folder.appendingPathComponent("toolset").appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
    }

    public func build(_ record: ToolsetRecord) async throws -> Built {
        guard let cli = AppleContainerSandbox.locateCLI() else {
            throw Failure.unavailable("Apple's container tool isn't installed, so toolsets can't be built.")
        }
        guard let trivy = Self.trivyPaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
        else {
            throw Failure.unavailable(
                "Trivy isn't installed (brew install trivy): a toolset image is scanned before it can be used."
            )
        }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-minions-toolset-build-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeContext(record, to: folder)

        let tag = Self.tag(record)
        Self.log.info("building toolset \(record.name, privacy: .public) \(record.version, privacy: .public)")
        let built = try await ProcessRunner.run(
            cli,
            [
                "build", "--progress", "plain", "--tag", tag,
                "--file", folder.appendingPathComponent("Containerfile").path, folder.path,
            ],
            stdin: nil,
            timeout: Self.buildTimeout,
            stdoutCap: 256 << 10,
            stderrCap: 256 << 10
        )
        var log = String(decoding: built.stdout + built.stderr, as: UTF8.self)
        guard built.status == 0, !built.timedOut else {
            throw Failure.build(built.timedOut ? "Timed out after 15 minutes.\n" + log : log)
        }
        let inspected = try await ProcessRunner.run(
            cli,
            ContainerArguments.imageInspect(tag),
            stdin: nil,
            timeout: .seconds(60),
            stdoutCap: 4 << 20,
            stderrCap: 64 << 10
        )
        guard inspected.status == 0,
            let digest = AppleContainerConfiguration.localDigest(fromInspectJSON: inspected.stdout)
        else { throw Failure.build("Built, but its digest couldn't be read.\n" + log) }

        let archive = folder.appendingPathComponent("image.tar")
        let emptyDockerConfig = folder.appendingPathComponent("docker-config", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyDockerConfig, withIntermediateDirectories: true)
        let saved = try await ProcessRunner.run(
            cli,
            ["image", "save", "--output", archive.path, tag],
            stdin: nil,
            timeout: .seconds(300),
            stdoutCap: 64 << 10,
            stderrCap: 64 << 10
        )
        guard saved.status == 0 else {
            throw Failure.build(
                "Built, but the image couldn't be saved for the scan.\n" + SandboxOutput.message(saved.stderr)
            )
        }
        // Trivy reads an OCI layout folder, not the archive (sandbox/README.md).
        let layout = folder.appendingPathComponent("image-oci", isDirectory: true)
        try FileManager.default.createDirectory(at: layout, withIntermediateDirectories: true)
        let extracted = try await ProcessRunner.run(
            URL(fileURLWithPath: "/usr/bin/tar"),
            ["-xf", archive.path, "-C", layout.path],
            stdin: nil,
            timeout: .seconds(300),
            stdoutCap: 64 << 10,
            stderrCap: 64 << 10
        )
        guard extracted.status == 0 else {
            throw Failure.build("Built, but the saved image couldn't be unpacked for the scan.")
        }
        let scanned = try await ProcessRunner.run(
            URL(fileURLWithPath: trivy),
            ["image", "--input", layout.path, "--format", "json", "--quiet", "--scanners", "vuln"],
            stdin: nil,
            timeout: Self.scanTimeout,
            stdoutCap: 32 << 20,
            stderrCap: 64 << 10,
            // The vulnerability DB is public: an empty Docker config keeps Trivy away from the
            // user's credential helpers (Docker Desktop's isn't on our PATH, and isn't needed).
            environment: ["DOCKER_CONFIG": emptyDockerConfig.path]
        )
        guard scanned.status == 0, let scan = Self.scan(fromTrivyJSON: scanned.stdout) else {
            throw Failure.build("Built, but the Trivy scan failed.\n" + SandboxOutput.message(scanned.stderr))
        }
        log += "\nTrivy: \(scan.summary)"
        return Built(
            image: tag,
            digest: digest,
            scan: scan,
            log: String(log.suffix(ToolsetRecord.maxLogBytes))
        )
    }

    /// Counts Trivy's findings by severity.
    public static func scan(fromTrivyJSON data: Data) -> ToolsetScan? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var bySeverity: [String: Int] = [:]
        for result in root["Results"] as? [[String: Any]] ?? [] {
            for vulnerability in result["Vulnerabilities"] as? [[String: Any]] ?? [] {
                bySeverity[vulnerability["Severity"] as? String ?? "UNKNOWN", default: 0] += 1
            }
        }
        let total = bySeverity.values.reduce(0, +)
        guard total > 0 else { return ToolsetScan(findings: 0, summary: "0 vulnerabilities") }
        let order = ["CRITICAL", "HIGH", "MEDIUM", "LOW", "UNKNOWN"]
        let parts = order.compactMap { s in bySeverity[s].map { "\($0) \(s.lowercased())" } }
        return ToolsetScan(
            findings: total,
            summary: "\(total) vulnerabilities: " + parts.joined(separator: ", ")
        )
    }
}
