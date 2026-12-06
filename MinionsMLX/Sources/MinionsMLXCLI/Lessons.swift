import ArgumentParser
import Foundation
import MinionsCore
import MinionsEngine
import MinionsMLX
import MinionsPresentation

/// SE-001c (D-100): draft short lessons from an agent's improvement memory, as Improve ▸ Memory
/// ▸ Draft Lessons does. They are stored as proposed (nothing reaches a proposer until kept).
struct Lessons: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Draft up to five lessons from an agent's improvement memory (stored as proposed)."
    )

    @OptionGroup var generation: GenerationOptions

    @Option(help: "The data folder whose memory to read and where the drafts are kept.")
    var data: String

    @Option(help: "The agent's name.")
    var agent: String

    @Flag(help: "Keep every drafted lesson (as if the user pressed Keep), then print the digest.")
    var keep = false

    func run() async throws {
        let stores = try TaskConsole.stores(in: data)
        guard
            let profile = try await stores.agents.agents().first(where: {
                $0.name.caseInsensitiveCompare(agent) == .orderedSame
            })
        else { throw ValidationError("There is no agent named \(agent) in \(data).") }
        let scope = ImprovementScope.agent(profile.id)
        let entries = try await stores.memory.memory(scope: scope, limit: 30)
        let backend = try await generation.backend()
        let coach = DefaultTeam.agents.first { $0.name == "Coach" }!.instructions
        let loop = ImprovementLoop(
            model: backend.model,
            verifierInstructions: "",
            coachInstructions: coach,
            modelID: profile.model
        )
        let started = Date()
        let drafted = try await loop.draftLessons(
            memory: ImprovementMemory.digest(entries),
            causes: entries.filter { $0.hypothesis.status != .refuted }.map(\.hypothesis.rootCause),
            ruledOut: entries.filter { $0.hypothesis.status == .refuted }.map(\.hypothesis.rootCause)
        )
        let lessons = drafted.map { ImprovementLesson(scope: scope, text: $0.text, causes: $0.causes) }
        try await stores.memory.addLessons(lessons)
        TaskConsole.note("drafted \(lessons.count) lesson(s) in \(Ask.seconds(since: started))")
        for lesson in lessons {
            print(
                "- \(lesson.text)"
                    + (lesson.causes.isEmpty ? "" : "  [from: \(lesson.causes.joined(separator: "; "))]")
            )
        }
        guard keep else { return }
        for lesson in lessons { try await stores.memory.setLessonStatus(id: lesson.id, .kept) }
        print(
            "\ndigest:\n"
                + (try await ImprovementMemory.digest(scope: scope, memory: stores.memory, limit: 30))
        )
    }
}
