import Foundation
import MinionsCore

/// Where each task's workspace copy is kept (ST-002): one per task, removed with the task. What is
/// stored is task content (file text), so it lives beside the task's steps and never in the audit
/// trail or a status event.
public protocol WorkspaceCopyStore: Sendable {
    /// Inserts or replaces the task's copy after `WorkspaceCopy.validate()`. Throws
    /// `TaskStoreError.taskNotFound` when the task does not exist.
    func save(_ copy: WorkspaceCopy) async throws

    func copy(taskID: UUID) async throws -> WorkspaceCopy?

    /// Reads, changes and writes the task's copy in one transaction, so a harvest and an apply
    /// running at the same time (even in two processes) cannot undo each other. Returns the stored
    /// result, or nil when the task has no copy. When `change` throws, or leaves a copy that does
    /// not validate, nothing is stored.
    @discardableResult
    func update(
        taskID: UUID,
        _ change: @escaping @Sendable (inout WorkspaceCopy) throws -> Void
    ) async throws -> WorkspaceCopy?

    func delete(taskID: UUID) async throws
}

extension WorkspaceCopy {
    static let maxRootBytes = 4096
    static let maxWarningBytes = 512

    /// The bounds a stored copy keeps: both file sets within the snapshot limits and made of
    /// allowed paths only, warnings bounded, and nothing marked applied that is not in the copy.
    /// Checked on the way into the store and again on the way out.
    public func validate() throws(WorkspaceChangeError) {
        guard root.hasPrefix("/"), root.utf8.count <= Self.maxRootBytes, !root.utf8.contains(0) else {
            throw .overLimits("the workspace folder's path is not usable")
        }
        try Self.validate(baseline, name: "the files copied in")
        try Self.validate(files, name: "the files the task left")
        guard warnings.count <= Self.maxWarnings,
            warnings.allSatisfy({ $0.utf8.count <= Self.maxWarningBytes })
        else { throw .overLimits("too many warnings") }
        guard applied.count <= 2 * WorkspaceSnapshot.maxFiles, applied.allSatisfy(Self.isAllowed) else {
            throw .overLimits("the list of applied files is not usable")
        }
    }

    private static func validate(_ files: [String: String], name: String) throws(WorkspaceChangeError) {
        guard files.count <= WorkspaceSnapshot.maxFiles else {
            throw .overLimits("\(name) are more than \(WorkspaceSnapshot.maxFiles)")
        }
        var total = 0
        for (path, text) in files {
            guard isAllowed(path) else { throw .overLimits("\(name) include a path that is not allowed") }
            let size = text.utf8.count
            guard size <= WorkspaceSnapshot.maxFileBytes, !text.utf8.contains(0) else {
                throw .overLimits("\(name) include a file that is too large or not text")
            }
            total += size
        }
        guard total <= WorkspaceSnapshot.maxTotalBytes else {
            throw .overLimits("\(name) are more than \(WorkspaceSnapshot.maxTotalBytes / (1024 * 1024)) MiB")
        }
    }
}
