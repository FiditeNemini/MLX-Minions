import Foundation
import MinionsCore

/// p7-map: a deterministic multi-agent fixture for the observer (Minions' acceptance check 2):
/// one run of an orchestrator that delegates to two agents, with tool calls, a question for the
/// user, a staged artifact, a failure, a cancelled task and one queued behind the model. Played
/// by `minions-mlx observe --demo` into a throwaway data folder; never written to a real one.
public enum ObserverDemo {
    public struct Step: Sendable {
        /// Seconds after the previous step.
        public var delay: Double
        public var event: StatusEvent
    }

    /// The run's three agents; pass the same ones to every run so a looping demo keeps A, B, C.
    public struct Agents: Sendable {
        public var lead = UUID()
        public var coder = UUID()
        public var tester = UUID()
        public init() {}
    }

    /// One run with fresh task ids, timestamped from `start`.
    public static func run(start: Date = Date(), agents: Agents = Agents()) -> [Step] {
        let lead = agents.lead
        let coder = agents.coder
        let tester = agents.tester
        let plan = UUID()
        let build = UUID()
        let check = UUID()
        let extra = UUID()
        var at = start
        var steps: [Step] = []
        func add(
            _ delay: Double,
            _ task: UUID,
            _ agent: UUID,
            _ kind: StatusEventKind,
            _ state: TaskState,
            parent: UUID? = nil,
            reason: WaitReason? = nil,
            tools: Int = 0,
            tokens: Int = 0
        ) {
            at = at.addingTimeInterval(delay)
            steps.append(
                Step(
                    delay: delay,
                    event: StatusEvent(
                        taskID: task,
                        agentID: agent,
                        parentID: parent,
                        event: kind,
                        state: state,
                        reason: reason,
                        timestamp: at,
                        toolCalls: tools,
                        tokens: tokens
                    )
                )
            )
        }
        add(0, plan, lead, .queued, .queued)
        add(1, plan, lead, .started, .running)
        add(1.5, plan, lead, .tool, .running, tools: 1, tokens: 220)
        add(1, plan, lead, .toolResult, .running, tools: 1, tokens: 220)
        add(1, build, coder, .queued, .queued, parent: plan)
        add(0.5, check, tester, .queued, .queued, parent: plan)
        add(1, build, coder, .started, .running, parent: plan)
        add(1, build, coder, .tool, .running, parent: plan, tools: 1, tokens: 400)
        add(1, check, tester, .started, .running, parent: plan)
        add(0.8, build, coder, .toolResult, .running, parent: plan, tools: 1, tokens: 400)
        add(0.7, check, tester, .tool, .running, parent: plan, tools: 1, tokens: 150)
        add(1, build, coder, .artifactStaged, .running, parent: plan, tools: 2, tokens: 900)
        add(1, check, tester, .question, .waiting, parent: plan, reason: .user, tools: 1, tokens: 300)
        add(2.5, check, tester, .answered, .running, parent: plan, tools: 1, tokens: 300)
        add(1, build, coder, .finished, .completed, parent: plan, tools: 2, tokens: 1200)
        add(1, check, tester, .tool, .running, parent: plan, tools: 2, tokens: 500)
        add(1, check, tester, .toolResult, .running, parent: plan, tools: 2, tokens: 500)
        add(1, check, tester, .finished, .failed, parent: plan, tools: 2, tokens: 650)
        add(1, extra, coder, .queued, .queued)
        add(0.5, extra, coder, .waiting, .running, reason: .modelSlot)
        add(1, plan, lead, .question, .waiting, reason: .user, tools: 1, tokens: 600)
        add(2, plan, lead, .answered, .running, tools: 1, tokens: 600)
        add(1, plan, lead, .artifactStaged, .running, tools: 2, tokens: 900)
        add(1, plan, lead, .applied, .running, tools: 2, tokens: 900)
        add(1, plan, lead, .finished, .completed, tools: 2, tokens: 1100)
        add(1, extra, coder, .finished, .cancelled)
        return steps
    }
}
