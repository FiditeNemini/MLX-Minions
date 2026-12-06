import Foundation
import MinionsCore

/// What the user does with an artifact on the Artifacts page (RT-016): preview it, save it to a
/// file, or stage it into its task's isolated copy so it reaches the folder only through the
/// reviewed apply (ST-002). Every read re-checks the recorded SHA-256 (`ArtifactStore.read`).
public enum ArtifactActionError: Error, Equatable, Sendable, LocalizedError {
    case notFound
    /// The file on disk no longer matches its recorded hash; it is never shown or written.
    case corrupted
    /// Queued, running or waiting: a live sandbox would overwrite the copy at its next harvest.
    case taskNotStopped
    /// The task never had a sandbox, so there is nothing to review the file against.
    case noIsolatedCopy
    /// Review shows text files only.
    case notText
    case badPath
    /// That path was already applied from this task; reviewing it again would be confusing.
    case alreadyApplied
    /// The copy would go over its limits (file count or size).
    case overLimits(String)

    public var errorDescription: String? {
        switch self {
        case .notFound: "That artifact is no longer there."
        case .corrupted: "The artifact's file no longer matches its checksum, so it can't be used."
        case .taskNotStopped: "Wait for the task to finish before staging into it."
        case .noIsolatedCopy: "Only Sandbox tasks can stage artifacts for review."
        case .notText: "Only text artifacts can be staged for review."
        case .badPath: "Choose a plain relative path inside the workspace, like docs/notes.md."
        case .alreadyApplied: "That path was already applied from this task; choose another."
        case .overLimits(let reason): "The task's copy can't take this file: \(reason)."
        }
    }
}

public struct ArtifactActions: Sendable {
    let stores: EngineStores

    public init(stores: EngineStores) { self.stores = stores }

    /// The content, hash-checked. The user may read every artifact; it is read as its owner.
    public func content(artifactID: UUID) async throws -> Data {
        let record = try await record(artifactID)
        return try await read(record)
    }

    /// Writes the hash-checked content to `url` (chosen by the user in a save panel, which has
    /// already confirmed any replacement) and audits it.
    public func save(artifactID: UUID, to url: URL) async throws {
        let record = try await record(artifactID)
        let data = try await read(record)
        try data.write(to: url, options: .atomic)
        try await stores.audit.append(
            AuditDraft(
                actor: .user,
                action: .artifactExported,
                outcome: .ok,
                taskID: record.taskID,
                detail: try AuditDetail(["artifact": .string(record.id.uuidString)])
            )
        )
    }

    /// Adds the artifact as `path` to its task's isolated copy, so the task's review lists it
    /// like any change the task made. Returns the updated copy.
    @discardableResult
    public func stage(artifactID: UUID, as path: String) async throws -> WorkspaceCopy {
        let record = try await record(artifactID)
        guard let task = try await stores.tasks.task(id: record.taskID) else {
            throw ArtifactActionError.notFound
        }
        guard task.state.isTerminal else { throw ArtifactActionError.taskNotStopped }
        guard WorkspaceCopy.isAllowed(path) else { throw ArtifactActionError.badPath }
        guard try await stores.workspaceCopies.copy(taskID: task.id) != nil else {
            throw ArtifactActionError.noIsolatedCopy
        }
        guard let text = String(data: try await read(record), encoding: .utf8), !text.contains("\0") else {
            throw ArtifactActionError.notText
        }
        let updated: WorkspaceCopy?
        do {
            updated = try await stores.workspaceCopies.update(taskID: task.id) { copy in
                if copy.applied.contains(path) { throw ArtifactActionError.alreadyApplied }
                copy.files[path] = text
                copy.revision = UUID()
            }
        } catch let error as WorkspaceChangeError {
            throw ArtifactActionError.overLimits(String(describing: error))
        }
        guard let updated else { throw ArtifactActionError.noIsolatedCopy }
        _ = try await stores.tasks.appendStep(
            taskID: task.id,
            NewTaskStep(
                kind: .event,
                content: "You staged the artifact \(record.name) as \(path) for review."
            )
        )
        try await stores.lifecycle.note(taskID: task.id, event: .artifactStaged, reason: nil)
        try await stores.audit.append(
            AuditDraft(
                actor: .user,
                action: .artifactStaged,
                outcome: .ok,
                taskID: task.id,
                detail: try AuditDetail(["artifact": .string(record.id.uuidString)])
            )
        )
        return updated
    }

    private func record(_ id: UUID) async throws -> ArtifactRecord {
        guard let record = try await stores.artifacts.record(id: id) else {
            throw ArtifactActionError.notFound
        }
        return record
    }

    private func read(_ record: ArtifactRecord) async throws -> Data {
        do {
            return try await stores.artifacts.read(
                id: record.id,
                as: ArtifactReader(taskID: record.taskID, agentID: record.agentID)
            )
        } catch ArtifactError.corrupted, ArtifactError.blobMissing {
            throw ArtifactActionError.corrupted
        } catch ArtifactError.notFound {
            throw ArtifactActionError.notFound
        }
    }
}
