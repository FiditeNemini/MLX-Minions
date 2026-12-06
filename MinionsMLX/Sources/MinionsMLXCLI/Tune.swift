import ArgumentParser
import Foundation
import MinionsCore
import MinionsEngine
import MinionsMLX
import MinionsStore

/// p8-tuner (RT-005): one tuning round on the MLX model, as the app's Tuning page runs it. The
/// proposal is recorded (in --data, else in memory) and never applied: approve it in the app.
struct Tune: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Ask the tuner for one model-profile change and benchmark it against the current profile."
    )

    @OptionGroup var generation: GenerationOptions

    @Option(help: "Keep the proposal in this data folder (default: in memory, nothing saved).")
    var data: String?

    @Option(help: "The kind of work (and benchmark suite): general, code, research or writing.")
    var taskType = "general"

    @Option(help: "Times each case runs per side.")
    var repeats = 2

    func run() async throws {
        guard let type = TaskType(rawValue: taskType) else {
            throw ValidationError(
                "--task-type is one of: \(TaskType.allCases.map(\.rawValue).joined(separator: ", "))."
            )
        }
        let stores = try data.map(TaskConsole.stores(in:)) ?? MinionsStores.inMemory()
        let backend = try await generation.backend()
        let modelID = backend.model.modelName
        let run = TuningRun(
            tuner: PinnedModel(backend.model, id: modelID),
            target: PinnedModel(backend.model, id: modelID),
            modelID: modelID,
            profiles: stores.modelProfiles,
            proposals: stores.tuning,
            benchStores: { try MinionsStores.inMemory() },
            sandbox: backend.sandbox,
            repeats: repeats,
            memory: stores.memory
        )
        let proposal = try await run.propose(type: type) { step in
            switch step {
            case .asking: TaskConsole.note("asking the tuner…")
            case .benchmarking(let done, let of):
                if done % 5 == 0 || done == of { TaskConsole.note("benchmark \(done)/\(of)") }
            }
        }
        let (a, b) = (proposal.evidence.current, proposal.evidence.candidate)
        print("proposal: \(proposal.summary)")
        print("rationale: \(proposal.rationale)")
        if let entry = try await stores.memory.memory(scope: TuningRun.scope(modelID, type), limit: 20)
            .first(where: { $0.attempts.contains { $0.id == proposal.id } })
        {
            print("cause (improvement memory): \(entry.hypothesis.rootCause)")
        }
        print(
            "passed: \(a.passes)/\(a.runs) → \(b.passes)/\(b.runs); hold-out \(a.holdOutPasses)/\(a.holdOutRuns) → \(b.holdOutPasses)/\(b.holdOutRuns)"
        )
        print(
            "verdict: \(proposal.evidence.verdict?.overall ?? "none") — \(proposal.evidence.verdict?.explanation ?? "")"
        )
        print("status: \(proposal.status.rawValue)")
    }
}
