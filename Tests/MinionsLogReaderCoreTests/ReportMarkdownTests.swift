import Testing

@testable import MinionsLogReaderCore

@Suite struct ReportMarkdownTests {
    @Test func blocksCoverTheReportsShapes() {
        let text = """
            ## Summary

            The store failed **twice**
            on launch.

            - one
            * two
            1. three

            ```diff
            - old
            + new
            ```
            # Done
            """
        #expect(
            ReportMarkdown.blocks(text) == [
                .heading(level: 2, text: "Summary"),
                .paragraph("The store failed **twice**\non launch."),
                .bullet(marker: "•", text: "one"),
                .bullet(marker: "•", text: "two"),
                .bullet(marker: "1.", text: "three"),
                .code(language: "diff", text: "- old\n+ new"),
                .heading(level: 1, text: "Done"),
            ]
        )
    }

    @Test func anUnclosedFenceStillShowsItsCode() {
        // While the report streams, a code block may not be closed yet.
        #expect(ReportMarkdown.blocks("```\nlet x = 1") == [.code(language: nil, text: "let x = 1")])
    }
}
