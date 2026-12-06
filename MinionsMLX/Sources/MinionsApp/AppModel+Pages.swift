import Foundation
import MinionsCore
import MinionsEngine
import MinionsPresentation

/// Artifacts, Messages and Audit (p6-pages: RT-015, RT-016, ST-007).
extension AppModel {
    /// Agent and task names for the pages' rows.
    var pageNames: PageNames {
        PageNames(
            agents: Dictionary(agents.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a }),
            tasks: Dictionary(tasks.tasks.map { ($0.id, $0.request) }, uniquingKeysWith: { a, _ in a })
        )
    }

    /// Changes whenever any task's status event arrives: the pages reload on it (new artifacts
    /// and messages come from running tasks; their events say which task, never what).
    var statusTick: Int { revisions.values.reduce(0, +) }

    func openTask(_ id: UUID) {
        selectedTaskID = id
        screen = .tasks
    }

    func openArtifact(_ id: UUID) {
        selectedArtifactID = id
        screen = .artifacts
    }

    func openAudit(task id: UUID) {
        auditTaskFilter = id
        screen = .audit
    }

    // MARK: Artifacts

    func recentArtifacts() async -> [ArtifactRecord] {
        do { return try await engine.stores.artifacts.recent(limit: 1000) } catch {
            report(error, doing: "list the artifacts")
            return []
        }
    }

    func artifactContent(_ id: UUID) async throws -> Data {
        try await ArtifactActions(stores: engine.stores).content(artifactID: id)
    }

    /// Returns a line for the page: what was saved where, or why not.
    func saveArtifact(_ id: UUID, to url: URL) async -> String {
        do {
            try await ArtifactActions(stores: engine.stores).save(artifactID: id, to: url)
            return "Saved to \(url.path(percentEncoded: false))."
        } catch {
            return "Not saved. \(Self.message(error))"
        }
    }

    func stageArtifact(_ id: UUID, as path: String) async -> (ok: Bool, message: String) {
        do {
            try await ArtifactActions(stores: engine.stores).stage(artifactID: id, as: path)
            return (true, "Staged as \(path). Review it in the task's changes before it reaches your folder.")
        } catch {
            return (false, "Not staged. \(Self.message(error))")
        }
    }

    // MARK: Messages

    func recentMessages() async -> [AgentMessage] {
        do { return try await engine.stores.messages.recent(limit: 1000) } catch {
            report(error, doing: "list the messages")
            return []
        }
    }

    // MARK: Audit

    func auditEntries(_ filter: AuditFilter, before: Int64?) async -> [AuditEntry] {
        do {
            return try await engine.stores.audit.entries(
                matching: filter,
                before: before,
                limit: AuditPage.pageSize
            )
        } catch {
            report(error, doing: "read the audit log")
            return []
        }
    }

    func verifyAudit() async -> (intact: Bool, text: String) {
        do { return AuditPage.summary(try await engine.stores.audit.verify()) } catch {
            return (false, "Couldn't check the chain: \(Self.message(error))")
        }
    }

    /// The save panel has already confirmed replacing a file; the old one goes to the Trash,
    /// because the log itself never overwrites.
    func exportAudit(to url: URL) async -> String {
        do {
            if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            }
            let head = try await engine.stores.audit.export(to: url)
            return "Exported \(head.entryCount) entries to \(url.lastPathComponent)."
        } catch {
            return "Not exported. \(Self.message(error))"
        }
    }

    nonisolated static func message(_ error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }
}
