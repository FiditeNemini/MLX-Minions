import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import SwiftUI

/// p8-tuner (RT-005, D-048): on demand, a tuner model proposes one model-profile change; the
/// benchmark measures it against the current profile; a change that wins waits here for the
/// user's approval, which saves a new profile version (Settings ▸ Models shows the history).
extension AppModel {
    func tuningProposals() async -> [TuningProposal] { (try? await engine.stores.tuning.proposals()) ?? [] }

    /// One run: ask the tuner, measure, record. Never applies anything.
    func runTuning(
        modelID: String,
        type: TaskType,
        tunerID: String,
        repeats: Int,
        progress: @escaping @Sendable (TuningProgress) -> Void
    ) async throws -> TuningProposal {
        let detail = try AuditDetail(["model": .string(modelID), "task_type": .string(type.rawValue)])
        try await engine.stores.audit.append(AuditDraft(actor: .user, action: .tuningStarted, detail: detail))
        let run = TuningRun(
            tuner: PinnedModel(engine.backend.model, id: tunerID),
            target: PinnedModel(engine.backend.model, id: modelID),
            modelID: modelID,
            profiles: engine.stores.modelProfiles,
            proposals: engine.stores.tuning,
            benchStores: { try MinionsStores.inMemory() },
            sandbox: engine.backend.sandbox,
            repeats: repeats,
            memory: engine.stores.memory
        )
        do {
            let proposal = try await run.propose(type: type, progress: progress)
            try await engine.stores.audit.append(
                AuditDraft(
                    actor: .system,
                    action: .tuningFinished,
                    detail: try AuditDetail([
                        "model": .string(modelID), "task_type": .string(type.rawValue),
                        "proposal": .string(proposal.id.uuidString),
                        "status": .string(proposal.status.rawValue),
                    ])
                )
            )
            return proposal
        } catch {
            _ = try? await engine.stores.audit.append(
                AuditDraft(actor: .system, action: .tuningFinished, outcome: .error, detail: detail)
            )
            throw error
        }
    }

    /// The user's approval: a new profile version, or "out of date" if the profile moved. Nil when
    /// decided, else why not.
    func approveTuning(_ id: UUID) async -> String? {
        do {
            let decided = try await TuningDecision.approve(
                id,
                proposals: engine.stores.tuning,
                profiles: engine.stores.modelProfiles,
                memory: engine.stores.memory
            )
            try await engine.stores.audit.append(
                AuditDraft(
                    actor: .user,
                    action: .tuningApproved,
                    detail: try AuditDetail([
                        "proposal": .string(id.uuidString), "status": .string(decided.status.rawValue),
                    ])
                )
            )
            return decided.status == .outOfDate
                ? "The profile changed after this was measured, so it was marked out of date. Propose again."
                : nil
        } catch {
            return AppModel.message(error)
        }
    }

    /// After a task finishes: a tuner change that real tasks do clearly worse with gets a
    /// rollback proposal (never applied by itself).
    func watchTuning() async {
        guard let tasks = try? await engine.stores.tasks.tasks(state: nil, agentID: nil),
            let made = try? await TuningRollback.watch(
                tasks: tasks,
                proposals: engine.stores.tuning,
                profiles: engine.stores.modelProfiles
            ), !made.isEmpty
        else { return }
        for proposal in made {
            _ = try? await engine.stores.audit.append(
                AuditDraft(
                    actor: .system,
                    action: .tuningRollbackProposed,
                    detail: try AuditDetail(["proposal": .string(proposal.id.uuidString)])
                )
            )
        }
    }

    func rejectTuning(_ id: UUID) async -> String? {
        do {
            _ = try await TuningDecision.reject(
                id,
                proposals: engine.stores.tuning,
                memory: engine.stores.memory
            )
            try await engine.stores.audit.append(
                AuditDraft(
                    actor: .user,
                    action: .tuningRejected,
                    detail: try AuditDetail(["proposal": .string(id.uuidString)])
                )
            )
            return nil
        } catch {
            return AppModel.message(error)
        }
    }
}

/// UAT 24 Nov: like a benchmark run, a tuning run belongs to the app, so leaving Tuning mid-run
/// and coming back shows its progress (the page used to forget it).
@MainActor @Observable
final class TuningSession {
    var modelID: String?
    var tunerID: String?
    var type: TaskType = .general
    var repeats = 2
    private(set) var running: Task<Void, Never>?
    private(set) var status: String?
    var problem: String?
    private(set) var proposals: [TuningProposal] = []

    var isRunning: Bool { running != nil }

    func start(_ model: AppModel) {
        guard running == nil, let modelID, let tunerID else { return }
        problem = nil
        status = "Asking the tuner…"
        let (type, repeats) = (type, repeats)
        running = Task {
            defer {
                running = nil
                status = nil
            }
            do {
                let made = try await model.runTuning(
                    modelID: modelID,
                    type: type,
                    tunerID: tunerID,
                    repeats: repeats
                ) { step in
                    Task { @MainActor in
                        switch step {
                        case .asking: self.status = "Asking the tuner…"
                        case .benchmarking(let done, let of):
                            self.status = "Benchmarking: \(done) of \(of) runs"
                        }
                    }
                }
                problem =
                    made.status == .pending
                    ? nil : "\(made.summary) didn't beat the current profile; kept in History."
            } catch is CancellationError {
                problem = "Stopped."
            } catch {
                problem = AppModel.message(error)
            }
            await reload(model)
        }
    }

    func stop() { running?.cancel() }

    func reload(_ model: AppModel) async { proposals = await model.tuningProposals() }
}

struct TuningScreen: View {
    @Environment(AppModel.self) private var model

    private var session: TuningSession { model.tuning }

    var body: some View {
        let status = session.status
        let problem = session.problem
        let proposals = session.proposals
        VStack(alignment: .leading, spacing: 12) {
            controls
            if let status {
                Label(status, systemImage: "hourglass").font(.callout).foregroundStyle(.secondary)
            }
            if let problem { Text(problem).font(.callout).foregroundStyle(.orange) }
            List {
                let waiting = proposals.filter { $0.status == .pending }
                Section {
                    if waiting.isEmpty {
                        Text("Nothing to approve. A change that beats the current profile appears here.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(waiting) { ProposalRow(proposal: $0, decide: decide) }
                } header: {
                    // UI pass 5 Dec: modifiers go on the header (on the Section, its header drew centred).
                    Text("Waiting for you (\(waiting.count))")
                        .tweakTag("tuning.inbox")
                }
                let earlier = proposals.filter { $0.status != .pending }
                if !earlier.isEmpty {
                    Section {
                        ForEach(earlier) { ProposalRow(proposal: $0, decide: nil) }
                    } header: {
                        // UI pass 5 Dec: modifiers go on the header (on the Section, its header drew centred).
                        Text("History")
                            .tweakTag("tuning.history")
                    }
                }
            }
            .accessibilityIdentifier("tuning.list")
        }
        .padding(16)
        .task {
            if session.modelID == nil {
                session.modelID = model.defaultModelID ?? model.installedModels.first?.id
            }
            if session.tunerID == nil {
                session.tunerID = model.defaultModelID ?? model.installedModels.first?.id
            }
            await session.reload(model)
        }
        .tweakTag("tuning.page")
    }

    private var controls: some View {
        @Bindable var session = session
        let type = session.type
        let repeats = session.repeats
        // UAT 26 Nov: a grid, so labels line up and "Kind of work" is never cut short.
        return VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow {
                    Picker("Model", selection: $session.modelID) {
                        ForEach(model.installedModels.map(\.id), id: \.self) {
                            Text($0).tag(String?.some($0))
                        }
                    }
                    .frame(minWidth: 260, maxWidth: 420)
                    .accessibilityIdentifier("tuning.model")
                    Picker("Kind of work", selection: $session.type) {
                        ForEach(TaskType.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .accessibilityIdentifier("tuning.type")
                }
                GridRow {
                    Picker("Tuner", selection: $session.tunerID) {
                        ForEach(model.installedModels.map(\.id), id: \.self) {
                            Text($0).tag(String?.some($0))
                        }
                    }
                    .frame(minWidth: 260, maxWidth: 420)
                    .help("The model that proposes the change")
                    .accessibilityIdentifier("tuning.tuner")
                    HStack {
                        Stepper("Repeats: \(repeats)", value: $session.repeats, in: 1...3).fixedSize()
                        Spacer()
                        if session.isRunning {
                            Button("Stop") { session.stop() }
                        } else {
                            Button("Propose a Change", systemImage: "dial.medium") { session.start(model) }
                                .buttonStyle(.borderedProminent)
                                .disabled(session.modelID == nil || session.tunerID == nil)
                                .accessibilityIdentifier("tuning.run")
                        }
                    }
                }
            }
            Text(
                "The tuner sees only settings and earlier results, never your tasks, and may change sampling, the per-turn token limit or the prompt addition. The \(type.title) suite then runs current against candidate (\(BenchCase.suite(type.rawValue).filter { !$0.web }.count) cases × \(repeats) × 2); a change that wins, without losing a hold-out case, waits for your approval. Tasks queue behind it while it runs."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .tweakTag("tuning.controls")
    }

    private func decide(_ id: UUID, _ approve: Bool) {
        Task {
            session.problem = approve ? await model.approveTuning(id) : await model.rejectTuning(id)
            await session.reload(model)
        }
    }

}

private struct ProposalRow: View {
    let proposal: TuningProposal
    let decide: ((UUID, Bool) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(proposal.summary).font(.headline).lineLimit(1)
                Spacer()
                Text(label).font(.caption).foregroundStyle(.secondary)
            }
            Text(
                "\(proposal.model) · \(proposal.taskType.title) · \(proposal.createdAt.formatted(date: .abbreviated, time: .shortened))"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            Text(proposal.rationale).font(.callout).lineLimit(3)
            Text(evidence).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(2)
            if let decide {
                HStack {
                    Spacer()
                    Button("Reject") { decide(proposal.id, false) }
                        .accessibilityIdentifier("tuning.reject")
                    Button("Approve") { decide(proposal.id, true) }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("tuning.approve")
                }
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var label: String {
        switch proposal.status {
        case .pending: proposal.restore == nil ? "Better" : "Rollback"
        case .notBetter: "Not better"
        case .approved: "Approved"
        case .rejected: "Rejected"
        case .outOfDate: "Out of date"
        }
    }

    private var evidence: String {
        let (a, b) = (proposal.evidence.current, proposal.evidence.candidate)
        let time = { (s: ConfigSummary) in
            s.medianWallMS.map { String(format: "%.1f s", Double($0) / 1000) } ?? "–"
        }
        let verdict = proposal.evidence.verdict.map { " · verdict: \($0.overall)" } ?? ""
        return
            "Passed \(a.passes)/\(a.runs) → \(b.passes)/\(b.runs) · hold-out \(a.holdOutPasses)/\(a.holdOutRuns) → \(b.holdOutPasses)/\(b.holdOutRuns) · median \(time(a)) → \(time(b))\(verdict)"
    }
}
