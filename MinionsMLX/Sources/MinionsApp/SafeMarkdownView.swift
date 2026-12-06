import MinionsPresentation
import SwiftUI

/// Untrusted markdown, laid out from `SafeMarkdown.blocks` (RT-017). Nothing in it can be
/// followed or fetched: the blocks carry no links, image URLs or HTML. `plain` shows the text as
/// it came.
struct SafeMarkdownView: View {
    let text: String
    var plain = false

    var body: some View {
        if plain {
            Text(verbatim: text)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(SafeMarkdown.blocks(text)) { block in
                    BlockView(block: block)
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .tweakTag("markdown.blocks")
        }
    }
}

private struct BlockView: View {
    let block: MarkdownBlock

    var body: some View {
        switch block.kind {
        case .heading(let level):
            Text(block.text)
                .font(
                    level == 1
                        ? .title2.weight(.semibold) : level == 2 ? .title3.weight(.semibold) : .headline
                )
                .padding(.top, 4)
        case .paragraph:
            Text(block.text)
        case .listItem(let marker, let depth):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marker)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 16, alignment: .trailing)
                Text(block.text)
            }
            .padding(.leading, CGFloat(depth - 1) * 18)
        case .quote:
            Text(block.text)
                .foregroundStyle(.secondary)
                .padding(.leading, 10)
                .overlay(alignment: .leading) {
                    Rectangle().fill(.quaternary).frame(width: 3)
                }
        case .code:
            ScrollView(.horizontal) {
                Text(block.text)
                    .font(.callout.monospaced())
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(10)
            }
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
        case .rule:
            Divider()
        case .table(let rows):
            ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                Text(cell).fontWeight(index == 0 ? .semibold : .regular)
                            }
                        }
                        if index == 0 { Divider() }
                    }
                }
                .padding(8)
            }
        }
    }
}

/// The Markdown / Plain text switch for agent output (RT-017), remembered app-wide.
struct FormatToggle: View {
    @Binding var plain: Bool

    var body: some View {
        Picker("Format", selection: $plain) {
            Text("Markdown").tag(false)
            Text("Plain text").tag(true)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
        .help("Show the agent's text formatted, or exactly as it was written")
        .accessibilityIdentifier("tasks.thread.format")
        .tweakTag("tasks.thread.format")
    }
}
