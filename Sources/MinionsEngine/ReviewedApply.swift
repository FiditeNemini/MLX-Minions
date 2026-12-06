import Foundation
import MinionsCore
import os

// ST-002: the two calls a front-end makes for reviewed apply. `changes` shows what a stopped task
// left in its copy; `applyChanges` writes the files the user named, and only those, to the
// workspace folder. No tool reaches either: only a user (CLI now, the app later) calls them.
// Every apply and every refusal is audited with counts and a fixed reason label, never a path or
// any content; a successful apply emits the content-free `applied` status event.

/// What an apply did.
public struct ApplyReport: Sendable, Equatable {
    /// Applied by this call, in the order asked.
    public var applied: [String]
    /// The first failure, which stopped the apply. Files applied before it stay applied.
    public var failure: WorkspaceChangeError?
    /// Asked for but not applied: the one that failed and everything after it.
    public var notApplied: [String]
    /// The review as it stands afterwards.
    public var review: ChangeReview

    public init(applied: [String], failure: WorkspaceChangeError?, notApplied: [String], review: ChangeReview)
    {
        self.applied = applied
        self.failure = failure
        self.notApplied = notApplied
        self.review = review
    }
}

extension WorkspaceChangeError {
    /// A fixed label for the audit trail: the kind of failure, never the path or the reason text.
    var auditLabel: String {
        switch self {
        case .staleReview: "stale_review"
        case .badSelection: "bad_selection"
        case .noChange: "no_change"
        case .conflict: "conflict"
        case .workspaceReplaced: "workspace_replaced"
        case .workspaceUnavailable: "workspace_unavailable"
        case .failed: "failed"
        case .overLimits: "over_limits"
        case .taskNotStopped: "task_not_stopped"
        case .nothingToReview: "nothing_to_review"
        }
    }
}

extension MinionsEngine {
    private static let applyLog = Logger(subsystem: "com.willdee.minions", category: "apply")

    /// The file changes a task left for review. Refused while the task is queued or running (its
    /// copy is not settled) and for a task without a copy.
    public func changes(taskID: UUID) async throws -> ChangeReview {
        try await settledCopy(taskID).review
    }

    /// Applies the named changes to the task's workspace folder, in order. `revision` must be the
    /// one of the review the user saw. The whole selection is checked first: one stale, unknown,
    /// already applied or conflicting file refuses it all and nothing is written. Then each file
    /// is checked again and applied; the first failure stops the apply, and what was applied
    /// before it stays applied and is recorded so.
    ///
    /// Throws when nothing was written; returns a report once anything may have been.
    public func applyChanges(
        taskID: UUID,
        revision: UUID,
        paths: [String],
        applier: WorkspaceApplier = WorkspaceApplier()
    ) async throws -> ApplyReport {
        let asked = Int64(paths.count)
        let copy: WorkspaceCopy
        do {
            copy = try await settledCopy(taskID)
            try applier.preflight(copy, revision: revision, paths: paths)
        } catch let error as WorkspaceChangeError {
            Self.applyLog.info(
                "apply refused for task \(taskID.uuidString, privacy: .public): \(error.auditLabel, privacy: .public)"
            )
            try await stores.audit.append(
                AuditDraft(
                    actor: .user,
                    action: .changesApplied,
                    outcome: .denied,
                    taskID: taskID,
                    detail: try AuditDetail(["files": .int(asked), "reason": .string(error.auditLabel)])
                )
            )
            throw error
        }

        // Written before the first file: a crash mid-apply still leaves a record that one began.
        let started = try await stores.audit.append(
            AuditDraft(
                actor: .user,
                action: .changesApplied,
                taskID: taskID,
                detail: try AuditDetail(["files": .int(asked), "phase": .string("started")])
            )
        )
        Self.applyLog.info(
            "applying \(paths.count) file(s) of task \(taskID.uuidString, privacy: .public) to its workspace"
        )

        var working = copy
        var applied: [String] = []
        var failure: WorkspaceChangeError?
        for path in paths {
            do {
                try applier.applyOne(&working, path: path)
            } catch {
                failure = error
                break
            }
            applied.append(path)
            // Recorded at once, against the stored copy: a harvest that landed meanwhile is kept,
            // and the file is marked only if it is still the change that was just written.
            let before = working.baseline[path]
            let after = working.files[path]
            do {
                let stored = try await stores.workspaceCopies.update(taskID: taskID) { stored in
                    if stored.baseline[path] == before, stored.files[path] == after {
                        stored.applied.insert(path)
                    }
                }
                if stored?.revision != revision {
                    failure = .staleReview
                    break
                }
            } catch {
                failure = .failed(path: path, reason: "it was written, but that could not be recorded")
                break
            }
        }

        var detail: [String: AuditValue] = [
            "files": .int(asked), "applied": .int(Int64(applied.count)), "phase": .string("finished"),
        ]
        if let failure { detail["reason"] = .string(failure.auditLabel) }
        try await stores.audit.append(
            AuditDraft(
                actor: .user,
                action: .changesApplied,
                outcome: failure == nil ? .ok : .error,
                taskID: taskID,
                parentSequence: started.sequence,
                detail: try AuditDetail(detail)
            )
        )
        if !applied.isEmpty {
            try await stores.lifecycle.note(taskID: taskID, event: .applied, reason: nil)
        }
        Self.applyLog.info(
            "applied \(applied.count) of \(paths.count) file(s) of task \(taskID.uuidString, privacy: .public)\(failure.map { ": stopped, " + $0.auditLabel } ?? "", privacy: .public)"
        )
        let review = try await stores.workspaceCopies.copy(taskID: taskID)?.review ?? working.review
        return ApplyReport(
            applied: applied,
            failure: failure,
            notApplied: Array(paths.dropFirst(applied.count)),
            review: review
        )
    }

    private func settledCopy(_ taskID: UUID) async throws -> WorkspaceCopy {
        guard let task = try await stores.tasks.task(id: taskID) else {
            throw TaskStoreError.taskNotFound(taskID)
        }
        guard task.state != .queued, task.state != .running else {
            throw WorkspaceChangeError.taskNotStopped(task.state)
        }
        guard let copy = try await stores.workspaceCopies.copy(taskID: taskID) else {
            throw WorkspaceChangeError.nothingToReview
        }
        return copy
    }
}
