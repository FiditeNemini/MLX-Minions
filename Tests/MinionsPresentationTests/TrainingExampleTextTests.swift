import Foundation
import MinionsCore
import MinionsEngine
import Testing

@testable import MinionsPresentation

// SE-004 (D-103): the task thread's Training Example menu says where the task stands and why.
@Suite struct TrainingExampleTextTests {
    private func status(_ verdict: TraceVerdict?, _ exclusion: TraceExclusion?, _ checks: [TraceCheck] = [])
        -> TraceDataset.Status
    {
        TraceDataset.Status(verdict: verdict, exclusion: exclusion, checks: checks)
    }

    @Test func includedTasksSayWhichCheckPutThemIn() {
        let both = status(.kept, nil, [.changesApplied, .userKept])
        #expect(TrainingExampleText.title(both) == "Training Example")
        #expect(
            TrainingExampleText.reason(both)
                == "In the training data: you applied its changes and you kept it."
        )
        #expect(TrainingExampleText.symbol(both) == "checkmark.seal.fill")
    }

    @Test func leftOutTasksSayWhy() {
        #expect(TrainingExampleText.title(status(.rejected, .userRejected)) == "Not for Training")
        #expect(TrainingExampleText.title(status(nil, .unverified)) == "Not a Training Example")
        for exclusion in TraceExclusion.allCases {
            #expect(!TrainingExampleText.reason(status(nil, exclusion)).isEmpty)
        }
        #expect(TrainingExampleText.reason(status(nil, .benchmarkPrompt)).contains("benchmark"))
    }

    @Test func onlyACompletedTaskNotAlreadyKeptCanBeKept() {
        #expect(TrainingExampleText.canKeep(status(nil, .unverified), state: .completed))
        #expect(!TrainingExampleText.canKeep(status(.kept, nil, [.userKept]), state: .completed))
        #expect(!TrainingExampleText.canKeep(status(nil, .notCompleted), state: .failed))
    }
}
