import Foundation
import MinionsCore

// toolsets (D-043): tools the Toolsmith writes in its sandbox, proposed for the user to review,
// built into a sandbox image with an MCP server only when the user approves the build, and usable
// by agents only after the user approves publication. This file: the record, its store and the
// `propose_toolset` tool. Building lives in MinionsContainer; review in the app.

public enum ToolsetState: String, Codable, Sendable, CaseIterable {
    /// Waiting for the user to read it and approve the build.
    case proposed
    case building
    /// Built and scanned; waiting for the user to approve publication.
    case built
    /// Usable: agents that list it run their sandbox tasks in its image.
    case published
    /// A newer version of the same toolset was published.
    case superseded
    case rejected
    /// The build failed (the log says why); can be rejected or built again.
    case failed

    public var title: String {
        switch self {
        case .proposed: "Waiting for review"
        case .building: "Building"
        case .built: "Built, waiting for publication"
        case .published: "Published"
        case .superseded: "Replaced by a newer version"
        case .rejected: "Rejected"
        case .failed: "Build failed"
        }
    }
}

/// The vulnerability scan of a built image (Trivy).
public struct ToolsetScan: Codable, Hashable, Sendable {
    public var findings: Int
    public var summary: String

    public init(findings: Int, summary: String) {
        self.findings = findings
        self.summary = summary
    }
}

public struct ToolsetRecord: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var version: String
    /// The files under `toolset/`, by path relative to it (toolset.json among them). Text only.
    public var files: [String: String]
    public var note: String
    public var taskID: UUID
    public var agentID: UUID
    public var state: ToolsetState
    public var createdAt: Date
    public var updatedAt: Date
    /// Set once built: the local image (`name:tag`) and its digest; the sandbox uses it by digest.
    public var image: String?
    public var digest: String?
    public var scan: ToolsetScan?
    /// The build's output (bounded) or why it failed.
    public var log: String?

    /// The image a task runs in, once published (by tag and digest).
    public var sandboxImage: SandboxImage? {
        guard state == .published, let image, let digest else { return nil }
        return SandboxImage(reference: image, digest: digest)
    }

    public var manifest: ToolsetManifest? {
        files["toolset.json"].flatMap { try? ToolsetManifest.decode(Data($0.utf8)) }
    }

    public init(
        id: UUID,
        name: String,
        version: String,
        files: [String: String],
        note: String,
        taskID: UUID,
        agentID: UUID,
        state: ToolsetState,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.files = files
        self.note = note
        self.taskID = taskID
        self.agentID = agentID
        self.state = state
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public static let maxFiles = 100
    public static let maxFileBytes = 256 * 1024
    public static let maxTotalBytes = 2 * 1024 * 1024
    public static let maxLogBytes = 32 * 1024
}

public enum ToolsetError: Error, Equatable, Sendable, LocalizedError {
    case invalid(String)
    case wrongState(String)
    case notFound

    public var errorDescription: String? {
        switch self {
        case .invalid(let why), .wrongState(let why): why
        case .notFound: "That toolset is no longer there."
        }
    }
}

public struct ToolsetDraft: Sendable {
    public var manifest: ToolsetManifest
    public var files: [String: String]
    public var note: String
    public var taskID: UUID
    public var agentID: UUID

    public init(manifest: ToolsetManifest, files: [String: String], note: String, taskID: UUID, agentID: UUID)
    {
        self.manifest = manifest
        self.files = files
        self.note = note
        self.taskID = taskID
        self.agentID = agentID
    }
}

public protocol ToolsetStore: Sendable {
    func propose(_ draft: ToolsetDraft) async throws -> ToolsetRecord
    /// Newest first.
    func all() async throws -> [ToolsetRecord]
    func record(id: UUID) async throws -> ToolsetRecord?
    /// proposed or failed → building.
    @discardableResult
    func markBuilding(id: UUID) async throws -> ToolsetRecord
    /// building → built.
    @discardableResult
    func markBuilt(id: UUID, image: String, digest: String, scan: ToolsetScan) async throws -> ToolsetRecord
    /// building → failed.
    @discardableResult
    func markFailed(id: UUID, log: String) async throws -> ToolsetRecord
    /// built → published; an earlier published version of the same name becomes superseded.
    @discardableResult
    func markPublished(id: UUID) async throws -> ToolsetRecord
    /// Anything not published → rejected.
    @discardableResult
    func reject(id: UUID) async throws -> ToolsetRecord
    /// The published version of `name`, if any.
    func published(name: String) async throws -> ToolsetRecord?
}

/// The state machine every store follows, kept in one place.
public enum ToolsetTransitions {
    public static func check(_ from: ToolsetState, to: ToolsetState) throws(ToolsetError) {
        let allowed: Bool =
            switch to {
            case .building: from == .proposed || from == .failed
            case .built, .failed: from == .building
            case .published: from == .built
            case .rejected: from != .published && from != .superseded && from != .rejected
            case .superseded: from == .published
            case .proposed: false
            }
        guard allowed else {
            throw .wrongState(
                "A toolset that is \(from.title.lowercased()) can't become \(to.title.lowercased())."
            )
        }
    }
}

// MARK: - The tool

public enum ToolsetTools {
    public static func all(sessions: SandboxSessions, stores: EngineStores) -> [any ToolHandler] {
        [ProposeToolsetTool(sessions: sessions, stores: stores)]
    }
}

struct ProposeToolsetTool: ToolHandler {
    let sessions: SandboxSessions
    let stores: EngineStores

    var spec: ToolSpec { BuiltinTools.spec("propose_toolset") }

    private struct Args: Decodable { var note: String? }

    func call(argumentsJSON: String, context: ToolContext) async throws -> ToolOutcome {
        let args: Args
        switch WorkspaceSandbox.decode(
            Args.self,
            from: argumentsJSON,
            allowed: ["note"],
            usage: "Expected {} or {\"note\": string}."
        ) {
        case .failure(let refusal): return .failure(refusal.text)
        case .success(let value): args = value
        }
        let opened: SandboxSessions.Opened
        switch try await SandboxTools.open(sessions, context) {
        case .failure(let refusal): return .failure(refusal.text)
        case .success(let value): opened = value
        }
        let sandbox = opened.sandbox
        let listing = try await sandbox.listFiles()
        let paths = listing.files.filter { $0.components.first == "toolset" && $0.components.count > 1 }
        guard paths.contains(where: { $0.components == ["toolset", "toolset.json"] }) else {
            return .failure(
                "There is no toolset/toolset.json in the sandbox. Write the tools under toolset/ and describe them in toolset/toolset.json first."
            )
        }
        guard paths.count <= ToolsetRecord.maxFiles else {
            return .failure("toolset/ holds more than \(ToolsetRecord.maxFiles) files.")
        }
        var files: [String: String] = [:]
        var total = 0
        for path in paths {
            let data: Data
            do { data = try await sandbox.readFile(path, maxBytes: ToolsetRecord.maxFileBytes) } catch {
                return .failure("\(path) can't be read: \(error.localizedDescription)")
            }
            guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
                return .failure("\(path) isn't a text file; a toolset holds text files only.")
            }
            total += data.count
            guard total <= ToolsetRecord.maxTotalBytes else { return .failure("toolset/ is over 2 MiB.") }
            files[path.components.dropFirst().joined(separator: "/")] = text
        }
        let manifest: ToolsetManifest
        do { manifest = try ToolsetManifest.decode(Data(files["toolset.json"]!.utf8)) } catch {
            return .failure("toolset/toolset.json: \(error.message). Fix it and propose again.")
        }
        let note = String((args.note ?? "").prefix(1000))
        let record = try await stores.toolsets.propose(
            ToolsetDraft(
                manifest: manifest,
                files: files,
                note: note,
                taskID: context.task.id,
                agentID: context.agent.id
            )
        )
        try await stores.audit.append(
            AuditDraft(
                actor: .agent(id: context.agent.id, name: context.agent.name),
                action: .toolsetProposed,
                taskID: context.task.id,
                detail: try AuditDetail([
                    "toolset": .string(record.name), "version": .string(record.version),
                    "files": .int(Int64(files.count)),
                ])
            )
        )
        let tools = manifest.tools.map(\.name).joined(separator: ", ")
        return .result(
            "Proposed \(record.name) \(record.version) (\(files.count) files; tools: \(tools)). Nothing is built yet: the user reads the files on the Toolsets page, approves the build, then approves publication. Until then no agent can use it."
        )
    }
}

// MARK: - Calling a published toolset's tools

/// Offers the tools of the task's published toolset (`ToolContext.toolset`), behind `sandbox`.
public struct ToolsetCallProvider: ToolProvider {
    let sessions: SandboxSessions

    public init(sessions: SandboxSessions) { self.sessions = sessions }

    public func handlers(for context: ToolContext) -> [any ToolHandler] {
        guard let toolset = context.toolset, toolset.sandboxImage != nil, let manifest = toolset.manifest
        else {
            return []
        }
        return manifest.tools.map { tool in
            ToolsetCallTool(
                sessions: sessions,
                spec: ToolSpec(
                    name: manifest.agentToolName(tool),
                    description: "\(tool.description) (toolset \(manifest.name) \(manifest.version))",
                    parametersJSONSchema: tool.inputSchemaJSON,
                    requires: .sandbox
                )
            )
        }
    }
}

/// Calls one toolset tool through the image's MCP server, inside the task's offline sandbox. The
/// JSON-RPC lines travel as one argv element to `printf`, never through shell parsing.
struct ToolsetCallTool: ToolHandler {
    let sessions: SandboxSessions
    let spec: ToolSpec
    static let timeout: Duration = .seconds(180)

    func call(argumentsJSON: String, context: ToolContext) async throws -> ToolOutcome {
        let opened: SandboxSessions.Opened
        switch try await SandboxTools.open(sessions, context) {
        case .failure(let refusal): return .failure(refusal.text)
        case .success(let value): opened = value
        }
        let request = ToolsetMCPServer.callRequest(tool: spec.name, argumentsJSON: argumentsJSON)
        let result = try await opened.sandbox.run(
            SandboxCommand(
                argv: [
                    "/bin/sh", "-c", "printf %s \"$1\" | python3 \(ToolsetMCPServer.path)", "sh", request,
                ],
                timeout: Self.timeout
            )
        )
        if result.timedOut { return .failure("The \(spec.name) tool timed out.") }
        let call = ToolsetMCPServer.parseCall(result.stdout)
        let text = SandboxTools.withNotice(opened.started, call.text.isEmpty ? "(no output)" : call.text)
        return call.isError ? .failure(text) : .result(text)
    }
}
