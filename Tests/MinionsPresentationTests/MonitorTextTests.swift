import Foundation
import MinionsCore
import MinionsEngine
import Testing

@testable import MinionsPresentation

// D-067: task text never reaches a terminal with its control characters.
@Suite struct MonitorTextTests {
    @Test func controlCharactersAreNeutralisedButLinesAndTabsStay() {
        let hostile = "ok\u{1B}[2J\u{1B}]0;pwned\u{07}\rhidden\u{202E}txt\nnext\tcol"
        let safe = MonitorText.terminalSafe(hostile)
        #expect(
            !safe.unicodeScalars.contains {
                $0 == "\u{1B}" || $0 == "\u{07}" || $0 == "\r" || $0 == "\u{202E}"
            }
        )
        #expect(safe.contains("\n") && safe.contains("\t"))
        #expect(safe.hasPrefix("ok\u{FFFD}[2J"))
    }

    @Test func longTextIsCut() {
        #expect(MonitorText.terminalSafe(String(repeating: "a", count: 50), limit: 10) == "aaaaaaaaaa…")
    }

    @Test func aTimelinePrintsEveryEntryWithItsFlags() {
        let id = UUID()
        let task = TaskRecord(
            id: id,
            agentID: UUID(),
            request: "tidy\u{1B}[31m up",
            createdAt: Date(timeIntervalSince1970: 0),
            updatedAt: Date(timeIntervalSince1970: 0)
        )
        let steps = [
            TaskStep(
                taskID: id,
                sequence: 1,
                kind: .toolCall,
                content: #"{"command":"sudo rm -rf /"}"#,
                toolName: "run_command",
                toolCallID: "c1",
                createdAt: Date(timeIntervalSince1970: 1)
            )
        ]
        let text = MonitorText.timeline(
            MonitorTimeline(detail: TaskDetail(task: task, steps: steps, messages: []), audit: [])
        )
        #expect(text.contains("toolCall run_command"))
        #expect(text.contains("! HIGH risky_command"))
        #expect(!text.contains("\u{1B}"))
    }
}
