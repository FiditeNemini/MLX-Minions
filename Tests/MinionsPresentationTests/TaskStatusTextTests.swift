import Foundation
import MinionsCore
import MinionsEngine
import MinionsPresentation
import Testing

// Fresh-install report (3 Dec): the thread's status text.
struct TaskStatusTextTests {
    @Test func aQueuedTaskNeverSaysWorkingAndSaysWhenItIsPaused() {
        #expect(TaskStatusText.footer(state: .queued, paused: false).hasPrefix("Queued"))
        #expect(TaskStatusText.footer(state: .queued, paused: true).contains("paused"))
        #expect(TaskStatusText.footer(state: .running, paused: false) == "Working…")
        #expect(TaskStatusText.footer(state: .running, paused: true).hasPrefix("Held"))
        #expect(TaskStatusText.footer(state: .waiting, paused: false) == "Waiting for a subtask…")
    }

    @Test func aQueuedTaskNamesTheModelItWillUse() {
        #expect(
            TaskStatusText.model(recorded: "Qwen", state: .completed, agentModel: nil, defaultModel: "X")
                == "Qwen"
        )
        #expect(
            TaskStatusText.model(recorded: nil, state: .queued, agentModel: nil, defaultModel: "Qwen")
                == "Qwen (default, when it starts)"
        )
        #expect(
            TaskStatusText.model(recorded: nil, state: .queued, agentModel: "Big", defaultModel: "Qwen")
                == "Big (when it starts)"
        )
        #expect(
            TaskStatusText.model(recorded: nil, state: .queued, agentModel: nil, defaultModel: nil)
                == "no model installed"
        )
    }

    @Test func aFailedTaskShowsItsCause() {
        #expect(
            TaskStatusText.failure(state: .failed, reason: interruptedTaskReason)
                == FailureCode.interrupted.summary
        )
        #expect(
            TaskStatusText.failure(state: .failed, reason: "budget: step limit reached")
                == "Stopped at its step limit"
        )
        #expect(TaskStatusText.failure(state: .completed, reason: nil) == nil)
    }
}
