import Foundation
import Testing

@testable import MinionsPresentation

// RT-017: untrusted markdown (agent output, web-derived text) is shown safely: raw HTML dropped,
// links shown as text with their URL and never followable, images shown as text so nothing is
// fetched. GitHub-flavoured blocks (headings, lists, quotes, code, rules, tables) keep their shape.

private func plain(_ blocks: [MarkdownBlock]) -> [String] { blocks.map { String($0.text.characters) } }

@Suite struct SafeMarkdownTests {
    @Test func blocksKeepTheirShape() {
        let blocks = SafeMarkdown.blocks(
            """
            # Title
            Para one.

            > quoted

            ```swift
            let x = 1
            ```
            ---
            """
        )
        #expect(blocks.map(\.kind) == [.heading(1), .paragraph, .quote, .code(language: "swift"), .rule])
        #expect(plain(blocks) == ["Title", "Para one.", "quoted", "let x = 1", ""])
    }

    @Test func listsCarryMarkersAndDepth() {
        let blocks = SafeMarkdown.blocks(
            """
            - a
              - b
            1. one
            2. two
            """
        )
        #expect(
            blocks.map(\.kind) == [
                .listItem(marker: "•", depth: 1), .listItem(marker: "•", depth: 2),
                .listItem(marker: "1.", depth: 1), .listItem(marker: "2.", depth: 1),
            ]
        )
        #expect(plain(blocks) == ["a", "b", "one", "two"])
    }

    @Test func rawHTMLIsDropped() {
        let blocks = SafeMarkdown.blocks(
            """
            Some <b>bold</b> <script>alert(1)</script>text.

            <div onclick="x()">block html</div>

            After.
            """
        )
        #expect(plain(blocks) == ["Some bold alert(1)text.", "After."])
    }

    @Test func linksBecomeTextWithTheirURL() throws {
        let blocks = SafeMarkdown.blocks(
            "See [the **docs**](https://example.com/d) and <https://auto.example/>."
        )
        let text = try #require(blocks.first?.text)
        #expect(String(text.characters) == "See the docs (https://example.com/d) and https://auto.example/.")
        #expect(text.runs.allSatisfy { $0.link == nil })
    }

    @Test func imagesBecomeTextAndAreNeverFetched() throws {
        let blocks = SafeMarkdown.blocks(
            "![a cat](https://img.example/cat.png) and ![](https://img.example/x.png)"
        )
        let text = try #require(blocks.first?.text)
        #expect(
            String(text.characters)
                == "[image: a cat · https://img.example/cat.png] and [image: untitled · https://img.example/x.png]"
        )
        #expect(text.runs.allSatisfy { $0.imageURL == nil && $0.link == nil })
    }

    @Test func inlineEmphasisSurvives() throws {
        let text = try #require(SafeMarkdown.blocks("**b** *i* `c` ~~s~~").first?.text)
        let intents = text.runs.compactMap(\.inlinePresentationIntent)
        #expect(intents.contains(.stronglyEmphasized))
        #expect(intents.contains(.emphasized))
        #expect(intents.contains(.code))
        #expect(intents.contains(.strikethrough))
    }

    @Test func tablesAreRowsOfCells() throws {
        let blocks = SafeMarkdown.blocks(
            """
            | a | [b](https://x.example) |
            |---|---|
            | 1 | 2 |
            """
        )
        #expect(blocks.count == 1)
        guard case .table(let rows) = blocks[0].kind else {
            Issue.record("expected a table")
            return
        }
        #expect(
            rows.map { $0.map { String($0.characters) } } == [["a", "b (https://x.example)"], ["1", "2"]]
        )
    }

    @Test func oversizedOrEmptyTextFallsBackToOneParagraph() {
        let huge = String(repeating: "# x\n", count: SafeMarkdown.maxBytes / 4 + 1)
        let blocks = SafeMarkdown.blocks(huge)
        #expect(blocks.count == 1 && blocks[0].kind == .paragraph)
        #expect(String(blocks[0].text.characters) == huge)
        #expect(SafeMarkdown.blocks("   ").isEmpty)
    }

    @Test func blockIDsAreStableAndUnique() {
        let a = SafeMarkdown.blocks("one\n\ntwo\n\nthree")
        #expect(Set(a.map(\.id)).count == 3)
        #expect(a.map(\.id) == SafeMarkdown.blocks("one\n\ntwo\n\nthree").map(\.id))
    }
}
