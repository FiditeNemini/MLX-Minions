import MinionsCore
import Testing

// RT-011: the legal task lifecycle.

@Suite struct TaskStateTests {
    @Test(arguments: [TaskState.completed, .failed, .cancelled])
    func terminalStatesNeverLeave(_ state: TaskState) {
        #expect(state.isTerminal)
        for next in TaskState.allCases { #expect(!state.canTransition(to: next)) }
    }

    @Test func legalMoves() {
        #expect(TaskState.queued.canTransition(to: .running))
        #expect(TaskState.queued.canTransition(to: .cancelled))
        #expect(TaskState.running.canTransition(to: .waiting))
        #expect(TaskState.running.canTransition(to: .completed))
        #expect(TaskState.running.canTransition(to: .failed))
        #expect(TaskState.running.canTransition(to: .cancelled))
        // Answering a question requeues the task.
        #expect(TaskState.waiting.canTransition(to: .queued))
        #expect(TaskState.waiting.canTransition(to: .cancelled))
    }

    @Test func illegalMoves() {
        #expect(!TaskState.queued.canTransition(to: .completed))
        #expect(!TaskState.queued.canTransition(to: .waiting))
        #expect(!TaskState.queued.canTransition(to: .queued))
        #expect(!TaskState.running.canTransition(to: .queued))
        #expect(!TaskState.running.canTransition(to: .running))
        #expect(!TaskState.waiting.canTransition(to: .running))
        #expect(!TaskState.waiting.canTransition(to: .completed))
    }

    @Test func budgetAndUsage() {
        let budget = TaskBudget(maxSteps: 3, maxTokens: 100, maxWallClockSeconds: 10)
        #expect(budget.isValid)
        #expect(!TaskBudget(maxSteps: 0, maxTokens: 1, maxWallClockSeconds: 1).isValid)
        #expect(!TaskUsage(steps: 2, tokens: 99).exceeds(budget))
        #expect(TaskUsage(steps: 3).exceeds(budget))
        #expect(TaskUsage(tokens: 100).exceeds(budget))
        #expect(TaskUsage(wallClockSeconds: 10).exceeds(budget))
        #expect(!TaskUsage(steps: -1).isNonNegative)
    }
}
