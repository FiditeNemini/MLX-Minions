import MinionsCore
import MinionsEngine
import MinionsPresentation
import SwiftUI

/// Agents ▸ Improve… (self-improve, D-043): the answer key, a run of the loop, the candidate
/// beside the live instructions, and the user's decision.
struct ImproveAgentSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let agent: AgentProfile

    @State private var cases: [AnswerKeyCase] = []
    @State private var savedCases: [AnswerKeyCase] = []
    @State private var keyProblem: String?
    @State private var level3 = false
    @State private var rounds = 5
    /// SE-001c: Coach candidates measured per round.
    @State private var candidates = 1
    @State private var running: Task<Void, Never>?
    @State private var status = ""
    @State private var result: ImprovementResult?
    /// SE-001: the memory's record of the candidate offered for a decision.
    @State private var pendingAttempt: UUID?
    @State private var problem: String?
    @State private var outcome: String?
    @State private var versions: [AgentVersion] = []
    @State private var tab = 0
    /// SE-001c: the Memory tab's contents, loaded when it opens.
    @State private var memory: ImprovementMemoryOverview?
    /// SE-006: the Improver's pending proposals for this agent.
    @State private var proposals: [ImproverProposal] = []
    /// D-099: each proposal's cited tasks; D-100: the agent's lessons (proposed and kept).
    @State private var cited: [UUID: [(id: UUID, title: String, state: TaskState)]] = [:]
    @State private var lessons: [ImprovementLesson] = []
    @State private var draftingLessons = false
    @State private var lessonProblem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Improve \(agent.name)").font(.title2.weight(.semibold))
                Spacer()
                Picker("", selection: $tab) {
                    Text("Answer Key").tag(0)
                    Text("Improve").tag(1)
                    Text("History").tag(2)
                    Text("Memory").tag(3)
                }
                .pickerStyle(.segmented)
                // UAT 24 Nov: an empty label plus a fixed width made the segments re-measure as
                // the sheet opened; hidden label, sized to its segments.
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("improve.tabs")
            }
            Text(
                "The answer key holds questions and the answers you would give. The Verifier grades \(agent.name)'s answers against it without changing anything; the Coach proposes one change to the instructions at a time and never sees the key. You decide what is kept."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            switch tab {
            case 0: keyEditor
            case 1: improvePane
            case 2: historyPane
            default: memoryPane
            }
            Divider()
            HStack {
                if let outcome { Text(outcome).font(.callout).accessibilityIdentifier("improve.outcome") }
                Spacer()
                Button("Close") {
                    running?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 860, height: 640)
        .task {
            cases = await model.answerKey(of: agent.id)
            savedCases = cases
            versions = await model.agentVersions(agent.id)
            if cases.isEmpty { cases = [AnswerKeyCase(input: "", expected: "")] }
        }
        .tweakTag("improve.sheet")
    }

    // MARK: Memory (SE-001c)

    /// What the Coach remembers about this agent and the problems seen in its real tasks.
    private var memoryPane: some View {
        Group {
            if let memory, !memory.isEmpty || !proposals.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if !proposals.isEmpty { proposalCards }
                        if !memory.causes.isEmpty || !lessons.isEmpty { lessonsSection }
                        if !memory.problems.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Problems in \(agent.name)'s recent tasks").font(.headline)
                                Text(
                                    "Counted from finished tasks (the latest 50 each time Improve or this tab opens). The Coach sees these counts, never the tasks."
                                )
                                .font(.caption).foregroundStyle(.secondary)
                                ForEach(memory.problems) { problem in
                                    HStack {
                                        Text(problem.label)
                                        Spacer()
                                        Text(problem.detail).foregroundStyle(.secondary).monospacedDigit()
                                    }
                                    .font(.callout)
                                }
                            }
                            .tweakTag("improve.memory.problems")
                        }
                        if !memory.causes.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Causes the Coach named").font(.headline)
                                ForEach(memory.causes) { cause in
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(alignment: .firstTextBaseline) {
                                            Text(cause.title).font(.callout.weight(.semibold))
                                                .fixedSize(horizontal: false, vertical: true)
                                            Spacer()
                                            Text(cause.status).font(.caption).foregroundStyle(.secondary)
                                        }
                                        ForEach(cause.attempts) { attempt in
                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(attempt.change).font(.callout)
                                                    .fixedSize(horizontal: false, vertical: true)
                                                Text(
                                                    "\(attempt.result) · \(attempt.decision) · \(attempt.date.formatted(date: .abbreviated, time: .shortened))"
                                                )
                                                .font(.caption).foregroundStyle(.secondary)
                                            }
                                            .padding(.leading, 12)
                                        }
                                    }
                                    Divider()
                                }
                            }
                            .tweakTag("improve.memory.causes")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if memory != nil {
                Text(
                    "Nothing remembered yet. Each Improve run records the cause the Coach named, the change, how it measured and your decision."
                )
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: tab) {
            guard tab == 3 else { return }
            memory = await model.improvementOverview(agent.id)
            proposals = await model.improverProposals(agent.id)
            lessons = await model.lessons(agent.id)
            for proposal in proposals where !proposal.evidence.isEmpty {
                cited[proposal.id] = await model.citedTasks(proposal.evidence)
            }
        }
        .accessibilityIdentifier("improve.memory")
        .tweakTag("improve.memory")
    }

    /// D-100: short lessons condensed from the memory. Drafted on request, kept or discarded by
    /// the user; kept lessons lead what the Coach and the Improver read.
    private var lessonsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Lessons").font(.headline)
                Spacer()
                if draftingLessons { ProgressView().controlSize(.small) }
                Button("Draft Lessons") {
                    draftingLessons = true
                    lessonProblem = nil
                    Task {
                        lessonProblem = await model.draftLessons(for: agent)
                        lessons = await model.lessons(agent.id)
                        draftingLessons = false
                    }
                }
                .disabled(draftingLessons || running != nil || (memory?.causes.isEmpty ?? true))
                .help(
                    "Condenses the causes and attempts below into up to five short lessons, on the agent's model"
                )
                .accessibilityIdentifier("improve.memory.draftLessons")
            }
            Text(
                "Kept lessons come first in what the Coach and the Improver read about \(agent.name); drafts reach nobody until you keep them."
            )
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            if let lessonProblem {
                Text("Couldn't draft lessons: \(lessonProblem)").font(.caption).foregroundStyle(.red)
            }
            ForEach(lessons) { lesson in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(lesson.text).font(.callout).fixedSize(horizontal: false, vertical: true)
                        if !lesson.causes.isEmpty {
                            Text("From: " + lesson.causes.joined(separator: "; ")).font(.caption)
                                .foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    Spacer()
                    if lesson.status == .proposed {
                        Button("Discard") { setLesson(lesson.id, .discarded) }
                        Button("Keep") { setLesson(lesson.id, .kept) }.buttonStyle(.borderedProminent)
                    } else {
                        Label("Kept", systemImage: "checkmark.circle").font(.caption).foregroundStyle(
                            .secondary
                        )
                        Button("Remove", systemImage: "trash") { setLesson(lesson.id, .discarded) }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                            .help("Stop using this lesson")
                    }
                }
                .padding(8)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .tweakTag("improve.memory.lessons")
    }

    private func setLesson(_ id: UUID, _ status: LessonStatus) {
        Task {
            await model.setLessonStatus(id, status)
            lessons = await model.lessons(agent.id)
        }
    }

    /// SE-006: proposals the Improver filed; measuring one runs the answer key.
    private var proposalCards: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Proposed by the Improver").font(.headline)
            ForEach(proposals) { proposal in
                VStack(alignment: .leading, spacing: 4) {
                    Text(proposal.change).font(.callout.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Cause: \(proposal.cause)").font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let tasks = cited[proposal.id], !tasks.isEmpty {
                        DisclosureGroup("Rests on \(tasks.count) task\(tasks.count == 1 ? "" : "s")") {
                            ForEach(tasks, id: \.id) { task in
                                HStack {
                                    Text(task.title).lineLimit(1)
                                    Text(task.state.rawValue).foregroundStyle(.secondary)
                                    Spacer()
                                    Button("Open") {
                                        model.openTask(task.id)
                                        dismiss()
                                    }
                                    .buttonStyle(.borderless)
                                }
                                .font(.caption)
                            }
                        }
                        .font(.caption)
                        .tweakTag("improve.memory.proposal.evidence")
                    }
                    HStack {
                        Text(
                            "\(proposal.proposer) · \(proposal.createdAt.formatted(date: .abbreviated, time: .shortened))"
                        )
                        .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Dismiss") {
                            Task {
                                await model.setProposalStatus(proposal.id, .dismissed)
                                proposals = await model.improverProposals(agent.id)
                            }
                        }
                        Button("Measure on the Answer Key") { measure(proposal) }
                            .buttonStyle(.borderedProminent)
                            .disabled(savedCases.isEmpty || running != nil)
                            .help(
                                savedCases.isEmpty
                                    ? "Save an answer key first" : "Run the answer key with both versions"
                            )
                            .accessibilityIdentifier("improve.memory.measure")
                    }
                }
                .padding(10)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .tweakTag("improve.memory.proposals")
    }

    // MARK: Answer key

    private var keyEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView {
                VStack(spacing: 10) {
                    ForEach($cases) { $row in
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Input").font(.caption).foregroundStyle(.secondary)
                                TextField("A question or request", text: $row.input, axis: .vertical)
                                    .lineLimit(2...6)
                                    .textFieldStyle(.roundedBorder)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Your answer").font(.caption).foregroundStyle(.secondary)
                                TextField("What you would answer", text: $row.expected, axis: .vertical)
                                    .lineLimit(2...6)
                                    .textFieldStyle(.roundedBorder)
                            }
                            Button {
                                cases.removeAll { $0.id == row.id }
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .help("Remove this case")
                            .padding(.top, 18)
                        }
                    }
                }
            }
            .accessibilityIdentifier("improve.key")
            HStack {
                Button("Add Case", systemImage: "plus") {
                    cases.append(AnswerKeyCase(input: "", expected: ""))
                }
                .disabled(cases.count >= AnswerKeyCase.maxCases)
                if let keyProblem { Text(keyProblem).font(.callout).foregroundStyle(.red) }
                Spacer()
                Text("\(cases.count) of \(AnswerKeyCase.maxCases)").font(.caption).foregroundStyle(.secondary)
                Button("Save Answer Key") {
                    Task {
                        keyProblem = await model.saveAnswerKey(cases, for: agent.id)
                        if keyProblem == nil {
                            savedCases = cases
                            outcome = "Answer key saved."
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(cases == savedCases)
                .accessibilityIdentifier("improve.saveKey")
            }
        }
    }

    // MARK: Improve

    private var improvePane: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                Picker("Level", selection: $level3) {
                    Text("Suggest one change").tag(false)
                    Text("Keep trying").tag(true)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                if level3 {
                    Stepper("Up to \(rounds) rounds", value: $rounds, in: 2...ImprovementLoop.maxRounds)
                        .fixedSize()
                }
                Stepper(
                    candidates == 1 ? "1 candidate per round" : "\(candidates) candidates per round",
                    value: $candidates,
                    in: 1...ImprovementLoop.maxCandidates
                )
                .fixedSize()
                .help(
                    "More candidates find better changes but take longer: each one runs the whole answer key."
                )
                .tweakTag("improve.candidates")
                Spacer()
                if running != nil {
                    Button("Stop") { running?.cancel() }
                } else {
                    Button("Run", systemImage: "play.fill") { run() }
                        .buttonStyle(.borderedProminent)
                        .disabled(savedCases.isEmpty)
                        .help(
                            savedCases.isEmpty ? "Save an answer key first" : "Measure, coach, measure again"
                        )
                        .accessibilityIdentifier("improve.run")
                }
            }
            Text(
                level3
                    ? "The Coach tries up to \(rounds) changes, each built on the best so far, and stops when every case passes. You still decide whether to keep the result."
                    : "The Coach proposes one change; both versions are measured on the answer key."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            if !status.isEmpty {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(status).font(.callout)
                }
                .accessibilityIdentifier("improve.status")
            }
            if let problem { Text(problem).font(.callout).foregroundStyle(.orange) }
            if let result { ResultView(agent: agent, cases: savedCases, result: result, decide: decide) }
            Spacer(minLength: 0)
        }
    }

    private func run() {
        problem = nil
        outcome = nil
        result = nil
        let agent = agent
        let instructions = model.agents.first { $0.id == agent.id }?.instructions ?? agent.instructions
        let cases = savedCases
        let rounds = level3 ? self.rounds : 1
        let candidates = self.candidates
        running = Task {
            do {
                let live = model.agents.first { $0.id == agent.id } ?? agent
                let loop = await model.improvementLoop(for: live)
                let memory = await model.improvementDigest(agent.id)
                let evidence = await model.problemDigest(agent.id)
                let refuted = await model.refutedChanges(agent.id)
                let found = try await loop.improve(
                    instructions: instructions,
                    cases: cases,
                    maxRounds: rounds,
                    memory: memory,
                    evidence: evidence,
                    candidates: candidates,
                    refuted: refuted
                ) {
                    progress in
                    Task { @MainActor in status = Self.describe(progress) }
                }
                pendingAttempt = await model.rememberImprovement(found, agent: live)
                result = found
            } catch is CancellationError {
                problem = "Stopped."
            } catch {
                problem = AppModel.message(error)
            }
            status = ""
            running = nil
        }
    }

    /// SE-006: measures an Improver proposal on the answer key like a Coach candidate; the result
    /// waits in the Improve tab for Accept or Reject, as any run's does.
    private func measure(_ proposal: ImproverProposal) {
        problem = nil
        outcome = nil
        result = nil
        tab = 1
        let agent = agent
        let instructions = model.agents.first { $0.id == agent.id }?.instructions ?? agent.instructions
        let cases = savedCases
        running = Task {
            do {
                let live = model.agents.first { $0.id == agent.id } ?? agent
                let loop = await model.improvementLoop(for: live)
                let found = try await loop.measure(
                    CoachCandidate(
                        change: proposal.change,
                        instructions: proposal.instructions,
                        cause: proposal.cause
                    ),
                    against: instructions,
                    cases: cases
                ) { progress in
                    Task { @MainActor in status = Self.describe(progress) }
                }
                pendingAttempt = await model.rememberImprovement(found, agent: live)
                await model.setProposalStatus(proposal.id, .measured)
                result = found
                if found.best == nil {
                    outcome = "The proposal didn't pass more cases than the current instructions."
                }
            } catch is CancellationError {
                problem = "Stopped."
            } catch {
                problem = AppModel.message(error)
            }
            status = ""
            running = nil
        }
    }

    static func describe(_ progress: ImprovementProgress) -> String {
        switch progress {
        case .evaluating(let version, let done, let of):
            "Measuring the \(version) version: case \(min(done + 1, of)) of \(of)…"
        case .coaching(let round): "The Coach is writing candidate \(round)…"
        }
    }

    private func decide(_ accept: Bool) {
        guard let result, let best = result.best else { return }
        let attempt = pendingAttempt
        pendingAttempt = nil
        Task { await model.decideImprovement(attempt, accepted: accept) }
        guard accept else {
            self.result = nil
            outcome = "Rejected. The live instructions are unchanged."
            return
        }
        Task {
            outcome = await model.acceptInstructions(
                best.candidate.instructions,
                change: best.candidate.change,
                passed: best.run.passed,
                total: best.run.total,
                for: agent.id,
                previous: (result.baseline.instructions, result.baseline.passed, result.baseline.total)
            )
            self.result = nil
            versions = await model.agentVersions(agent.id)
        }
    }

    // MARK: History

    private var historyPane: some View {
        List(versions) { version in
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Version \(version.version)").font(.headline)
                    if let passed = version.passed, let total = version.total {
                        Text("\(passed)/\(total) on the answer key").font(.caption).foregroundStyle(
                            .secondary
                        )
                    }
                    Spacer()
                    Text(version.createdAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Restore") {
                        Task {
                            let current = model.agents.first { $0.id == agent.id }?.instructions ?? ""
                            outcome = await model.acceptInstructions(
                                version.instructions,
                                change: "Restored version \(version.version)",
                                passed: version.passed,
                                total: version.total,
                                for: agent.id,
                                previous: (current, nil, nil)
                            )
                            versions = await model.agentVersions(agent.id)
                        }
                    }
                    .disabled(version.instructions == model.agents.first { $0.id == agent.id }?.instructions)
                }
                Text(version.change).font(.callout)
            }
        }
        .overlay {
            if versions.isEmpty {
                ContentUnavailableView(
                    "No Versions Yet",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("Accepting a change keeps the version it replaces here.")
                )
            }
        }
    }
}

/// The run's outcome: scores, the change, the instructions diff and each case's verdicts.
private struct ResultView: View {
    let agent: AgentProfile
    let cases: [AnswerKeyCase]
    let result: ImprovementResult
    let decide: (Bool) -> Void

    var body: some View {
        let base = result.baseline
        VStack(alignment: .leading, spacing: 8) {
            if let best = result.best {
                HStack {
                    Label(
                        "Current \(base.passed)/\(base.total) → candidate \(best.run.passed)/\(best.run.total)",
                        systemImage: "chart.line.uptrend.xyaxis"
                    )
                    .font(.headline)
                    Spacer()
                    Button("Reject") { decide(false) }
                        .accessibilityIdentifier("improve.reject")
                    Button("Accept Change") { decide(true) }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("improve.accept")
                }
                Text("Change: \(best.candidate.change)").font(.callout)
                Text("\(result.rounds.count) candidate\(result.rounds.count == 1 ? "" : "s") tried.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack(alignment: .top, spacing: 12) {
                    diff(before: base.instructions, after: best.candidate.instructions)
                    verdicts(base: base, candidate: best.run)
                }
            } else {
                Label(
                    base.passed == base.total
                        ? "Every case already passes (\(base.passed)/\(base.total)). Add cases where \(agent.name) falls short."
                        : "No candidate beat the current \(base.passed)/\(base.total) after \(result.rounds.count) tr\(result.rounds.count == 1 ? "y" : "ies"). Nothing changed.",
                    systemImage: "equal.circle"
                )
                .font(.headline)
                verdicts(base: base, candidate: nil)
            }
        }
        .accessibilityIdentifier("improve.result")
    }

    private func diff(before: String, after: String) -> some View {
        let d = FileDiff(before: before, after: after)
        return ScrollView {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(d.lines) { line in
                    Text(line.rendered)
                        .font(.caption.monospaced())
                        .foregroundStyle(
                            line.kind == .added ? .green : line.kind == .removed ? .red : .secondary
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, maxHeight: 260)
        .padding(6)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
    }

    private func verdicts(base: EvaluationRun, candidate: EvaluationRun?) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(cases.enumerated()), id: \.element.id) { n, c in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(n + 1). \(c.input)").font(.caption.weight(.semibold)).lineLimit(2)
                        grade("Current", base.grades.first { $0.caseID == c.id })
                        if let candidate { grade("Candidate", candidate.grades.first { $0.caseID == c.id }) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: 260)
    }

    @ViewBuilder private func grade(_ label: String, _ grade: CaseGrade?) -> some View {
        if let grade {
            Label(
                "\(label): \(grade.reason)",
                systemImage: grade.pass ? "checkmark.circle.fill" : "xmark.circle.fill"
            )
            .font(.caption)
            .foregroundStyle(grade.pass ? .green : .red)
            .help("Answer: \(grade.answer)")
        }
    }
}
