import Foundation
import MinionsEngine
import Testing

@testable import MinionsPresentation

// p6-review (ST-002): a task's changed files shown for review, a line diff per file with context,
// and a selection the user builds file by file. There is no "apply all" without looking: the
// selection starts empty, and only files still waiting can be chosen.

@Suite struct FileDiffTests {
    @Test func changedLinesWithThreeLinesOfContext() {
        let before = (1...10).map { "l\($0)" }.joined(separator: "\n") + "\n"
        var lines = (1...10).map { "l\($0)" }
        lines[4] = "L5"
        let diff = FileDiff(before: before, after: lines.joined(separator: "\n") + "\n")
        #expect(diff.added == 1 && diff.removed == 1)
        #expect(
            diff.lines.map(\.rendered) == [
                "@@ line 2 @@", "  l2", "  l3", "  l4", "- l5", "+ L5", "  l6", "  l7", "  l8",
            ]
        )
        #expect(diff.lines.first { $0.kind == .removed }?.oldNumber == 5)
        #expect(diff.lines.first { $0.kind == .added }?.newNumber == 5)
    }

    @Test func farApartChangesAreSeparateHunks() {
        let old = (1...20).map { "l\($0)" }
        var new = old
        new[0] = "first"
        new[19] = "last"
        let diff = FileDiff(before: old.joined(separator: "\n"), after: new.joined(separator: "\n"))
        #expect(diff.lines.filter { $0.kind == .hunk }.count == 2)
    }

    @Test func addedAndDeletedFiles() {
        #expect(
            FileDiff(before: nil, after: "a\nb\n").lines.map(\.rendered) == ["@@ line 1 @@", "+ a", "+ b"]
        )
        #expect(FileDiff(before: "a\n", after: nil).lines.map(\.rendered) == ["@@ line 1 @@", "- a"])
        #expect(FileDiff(before: "same\n", after: "same\n").lines.isEmpty)
    }

    @Test func hugeFilesAreSummarised() {
        let big = String(repeating: "x\n", count: FileDiff.maxLines + 1)
        let diff = FileDiff(before: big, after: "y\n")
        #expect(diff.lines.isEmpty)
        #expect(diff.summary == "\(FileDiff.maxLines + 1) lines before, 1 after: too long to compare here")
    }
}

@Suite struct ReviewSelectionTests {
    let review = ChangeReview(
        revision: UUID(),
        files: [
            ChangeFile(path: "a.txt", before: "1", after: "2"),
            ChangeFile(path: "new.txt", before: nil, after: "n"),
            ChangeFile(path: "old.txt", before: "o", after: nil),
            ChangeFile(path: "done.txt", before: "d", after: "e", applied: true),
        ],
        warnings: ["copy over limits"]
    )

    @Test func kindsAreNamed() {
        #expect(review.files.map { ChangeKind($0) } == [.modified, .added, .deleted, .modified])
        #expect(ChangeKind.deleted.title == "Deleted")
    }

    @Test func nothingIsSelectedUntilTheUserChooses() {
        var selection = ReviewSelection(review)
        #expect(selection.selected.isEmpty && !selection.canApply)
        #expect(selection.waiting.map(\.path) == ["a.txt", "new.txt", "old.txt"])
        selection.toggle("a.txt")
        selection.toggle("done.txt")  // already applied: not selectable
        selection.toggle("ghost.txt")  // not in the review
        #expect(selection.selected == ["a.txt"])
        #expect(selection.canApply)
        #expect(selection.orderedSelection == ["a.txt"])
        selection.toggle("a.txt")
        #expect(selection.selected.isEmpty)
    }

    @Test func selectingAllWaitingKeepsTheReviewOrder() {
        var selection = ReviewSelection(review)
        selection.selectAllWaiting()
        #expect(selection.orderedSelection == ["a.txt", "new.txt", "old.txt"])
        selection.clear()
        #expect(selection.selected.isEmpty)
    }

    @Test func aNewReviewKeepsOnlyChoicesStillWaiting() {
        var selection = ReviewSelection(review)
        selection.selectAllWaiting()
        var next = review
        next.revision = UUID()
        next.files[0].applied = true
        selection.update(next)
        #expect(selection.orderedSelection == ["new.txt", "old.txt"])
        #expect(selection.review.revision == next.revision)
    }

    @Test func theApplyButtonSaysHowMany() {
        var selection = ReviewSelection(review)
        #expect(selection.applyTitle == "Apply")
        selection.toggle("a.txt")
        #expect(selection.applyTitle == "Apply 1 File")
        selection.toggle("new.txt")
        #expect(selection.applyTitle == "Apply 2 Files")
    }
}
