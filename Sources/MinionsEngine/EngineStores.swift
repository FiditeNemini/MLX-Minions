import Foundation
import MinionsCore

/// The persistence the engine works on, as protocols only. `MinionsStore` builds the real set
/// (SQLite, artifact files, Keychain) and an in-memory set for the stub backend and tests; the
/// composition root (app, CLI) hands one to `MinionsEngine`.
public struct EngineStores: Sendable {
    public var agents: any AgentStore
    public var tasks: any TaskStore
    /// The only way to change a task's state: the change, its status event and its audit entry
    /// commit together.
    public var lifecycle: any TaskLifecycle
    public var audit: any AuditLog
    public var status: any StatusOutbox
    public var artifacts: any ArtifactStore
    public var messages: any MessageStore
    public var credentials: any CredentialStore
    /// ST-002: each sandbox task's copy of its workspace, for the review and the reviewed apply.
    public var workspaceCopies: any WorkspaceCopyStore
    /// RT-007: how each model is driven per task type, versioned.
    public var modelProfiles: any ModelProfileStore
    /// self-improve (D-043): answer keys and agent versions.
    public var improvement: any ImprovementStore
    /// toolsets (D-043): proposed, built and published toolsets.
    public var toolsets: any ToolsetStore
    /// p8-templates (RT-019).
    public var templates: any TemplateStore
    /// p8-schedules (RT-020).
    public var schedules: any ScheduleStore
    /// p8-skills (RT-018).
    public var skills: any SkillStore
    /// p8-tuner (RT-005): tuning proposals and their evidence.
    public var tuning: any TuningStore
    /// p9-import (OP-010): Minions task history, read-only.
    public var history: any ImportedHistoryStore
    /// p7-observer (OB-003): ranges shared with viewers for replay.
    public var recordings: any ObserverRecordingStore
    /// SE-001 (D-082): what the improvers tried and how it went.
    public var memory: any ImprovementMemoryStore

    public init(
        agents: any AgentStore,
        tasks: any TaskStore,
        lifecycle: any TaskLifecycle,
        audit: any AuditLog,
        status: any StatusOutbox,
        artifacts: any ArtifactStore,
        messages: any MessageStore,
        credentials: any CredentialStore,
        workspaceCopies: any WorkspaceCopyStore,
        modelProfiles: any ModelProfileStore,
        improvement: any ImprovementStore,
        toolsets: any ToolsetStore,
        templates: any TemplateStore,
        schedules: any ScheduleStore,
        skills: any SkillStore,
        tuning: any TuningStore,
        history: any ImportedHistoryStore,
        recordings: any ObserverRecordingStore,
        memory: any ImprovementMemoryStore
    ) {
        self.memory = memory
        self.recordings = recordings
        self.history = history
        self.tuning = tuning
        self.skills = skills
        self.schedules = schedules
        self.templates = templates
        self.toolsets = toolsets
        self.modelProfiles = modelProfiles
        self.improvement = improvement
        self.agents = agents
        self.tasks = tasks
        self.lifecycle = lifecycle
        self.audit = audit
        self.status = status
        self.artifacts = artifacts
        self.messages = messages
        self.credentials = credentials
        self.workspaceCopies = workspaceCopies
    }
}

/// What launch recovery did. Counts only.
public struct LaunchRecovery: Sendable, Equatable {
    /// Tasks a previous process left running or queued, now failed as interrupted (ST-009).
    public var interruptedTasks: [UUID]
    public var artifacts: ArtifactSweepReport
    /// Sandboxes an earlier run left behind, now removed (runtime names).
    public var sandboxesRemoved: [String]
    /// Why leftover sandboxes weren't checked (runtime unavailable or failed); nil when they were.
    /// Never fails recovery: a missing container runtime mustn't stop the queue.
    public var sandboxSweepSkipped: String?

    public init(
        interruptedTasks: [UUID],
        artifacts: ArtifactSweepReport,
        sandboxesRemoved: [String] = [],
        sandboxSweepSkipped: String? = nil
    ) {
        self.interruptedTasks = interruptedTasks
        self.artifacts = artifacts
        self.sandboxesRemoved = sandboxesRemoved
        self.sandboxSweepSkipped = sandboxSweepSkipped
    }
}

extension MinionsEngine {
    /// Run once per process, before anything is queued: marks tasks a previous process left
    /// running as interrupted (nothing that ran restarts by itself, ST-009; queued ones stay queued,
    /// D-112) and removes artifact
    /// files that have no record. Then removes every sandbox left over: after recovery no task of
    /// this process is running, so none of its own is kept. The runtime keeps the sandboxes of other
    /// live processes (a CLI run beside the app, D-143).
    public func recoverAtLaunch() async throws -> LaunchRecovery {
        let interrupted = try await stores.lifecycle.recoverInterrupted()
        let swept = try await stores.artifacts.sweepOrphans()
        var report = LaunchRecovery(interruptedTasks: interrupted, artifacts: swept)
        switch await backend.sandbox.availability() {
        case .unavailable(let reason):
            report.sandboxSweepSkipped = reason
        case .available:
            do {
                report.sandboxesRemoved = try await backend.sandbox.removeLeftovers(keeping: [])
            } catch {
                report.sandboxSweepSkipped = error.localizedDescription
            }
        }
        return report
    }
}
