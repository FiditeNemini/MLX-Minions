import Foundation
import MinionsContainer
import MinionsCore
import MinionsEngine

/// toolsets (D-043): the user's two approvals. Build runs `ToolsetBuilder` (container build +
/// Trivy); publish makes it usable by agents that name it. Every step is audited.
extension AppModel {
    func toolsetRecords() async -> [ToolsetRecord] {
        (try? await engine.stores.toolsets.all()) ?? []
    }

    func publishedToolsetNames() async -> [String] {
        Set(await toolsetRecords().filter { $0.state == .published }.map(\.name)).sorted()
    }

    /// Approve Build: building → built (digest, scan) or failed (log). Returns a line for the page.
    func buildToolset(_ id: UUID) async -> String {
        let store = engine.stores.toolsets
        do {
            let record = try await store.markBuilding(id: id)
            do {
                let built = try await ToolsetBuilder().build(record)
                try await store.markBuilt(id: id, image: built.image, digest: built.digest, scan: built.scan)
                try await auditToolset(.toolsetBuilt, record, ["findings": .int(Int64(built.scan.findings))])
                return "Built \(record.name) \(record.version): \(built.scan.summary)."
            } catch {
                let why = AppModel.message(error)
                try await store.markFailed(id: id, log: why)
                try await auditToolset(.toolsetBuilt, record, ["failed": .bool(true)], outcome: .error)
                return "The build failed: \(String(why.prefix(300)))"
            }
        } catch {
            return "Not built: \(AppModel.message(error))"
        }
    }

    func publishToolset(_ id: UUID) async -> String {
        do {
            let record = try await engine.stores.toolsets.markPublished(id: id)
            try await auditToolset(.toolsetPublished, record, [:])
            return "Published \(record.name) \(record.version). Agents that name it now run with it."
        } catch {
            return "Not published: \(AppModel.message(error))"
        }
    }

    func rejectToolset(_ id: UUID) async -> String {
        do {
            let record = try await engine.stores.toolsets.reject(id: id)
            try await auditToolset(.toolsetRejected, record, [:])
            return "Rejected \(record.name) \(record.version)."
        } catch {
            return "Not rejected: \(AppModel.message(error))"
        }
    }

    private func auditToolset(
        _ action: AuditAction,
        _ record: ToolsetRecord,
        _ extra: [String: AuditValue],
        outcome: AuditOutcome = .ok
    ) async throws {
        var detail: [String: AuditValue] = [
            "toolset": .string(record.name), "version": .string(record.version),
        ]
        detail.merge(extra) { _, new in new }
        try await engine.stores.audit.append(
            AuditDraft(
                actor: .user,
                action: action,
                outcome: outcome,
                taskID: record.taskID,
                detail: try AuditDetail(detail)
            )
        )
    }
}
