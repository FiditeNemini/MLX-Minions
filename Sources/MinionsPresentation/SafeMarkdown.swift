import Foundation

/// One block of safely rendered markdown. `text` carries only inline emphasis
/// (`inlinePresentationIntent`): no links, no image URLs, no HTML.
public struct MarkdownBlock: Equatable, Sendable, Identifiable {
    public enum Kind: Equatable, Sendable {
        case heading(Int)
        case paragraph
        /// `marker` is "•", "3." or "" for a later paragraph of the same item.
        case listItem(marker: String, depth: Int)
        case quote
        case code(language: String?)
        case rule
        /// Rows of cells; the first row is the header.
        case table([[AttributedString]])
    }

    public let id: String
    public let kind: Kind
    public let text: AttributedString
}

/// RT-017: renders untrusted markdown (agent output, web-derived text) as data for the view.
/// Raw HTML is dropped; a link is shown as its text plus its URL and is never followable; an
/// image is shown as `[image: alt · url]` and never fetched. Parsing is Foundation's
/// (GitHub-flavoured); this only reshapes and sanitises what it returns.
public enum SafeMarkdown {
    /// Larger text is shown as one plain paragraph rather than parsed.
    public static let maxBytes = 256 * 1024

    public static func blocks(_ source: String) -> [MarkdownBlock] {
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        guard source.utf8.count <= maxBytes,
            let parsed = try? AttributedString(
                markdown: source,
                options: .init(interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible)
            )
        else {
            return [MarkdownBlock(id: "b0", kind: .paragraph, text: AttributedString(source))]
        }

        var groups: [Group] = []
        for run in parsed.runs {
            if let inline = run.inlinePresentationIntent, !inline.isDisjoint(with: [.inlineHTML, .blockHTML])
            {
                continue  // raw HTML: dropped
            }
            guard let intent = run.presentationIntent, let leaf = intent.components.first else { continue }
            var piece = AttributedString(parsed[run.range])
            piece.presentationIntent = nil
            if let table = intent.components.first(where: { if case .table = $0.kind { true } else { false } }
            ) {
                let row = intent.components.first {
                    switch $0.kind {
                    case .tableRow, .tableHeaderRow: true
                    default: false
                    }
                }
                let column: Int
                if case .tableCell(let c) = leaf.kind { column = c } else { column = 0 }
                if groups.last?.identity != table.identity {
                    groups.append(Group(identity: table.identity, components: intent.components))
                }
                groups[groups.count - 1].addCell(row: row?.identity ?? 0, column: column, piece)
                continue
            }
            if groups.last?.identity != leaf.identity {
                groups.append(Group(identity: leaf.identity, components: intent.components))
            }
            groups[groups.count - 1].text.append(piece)
        }

        var seenItems = Set<Int>()
        var out: [MarkdownBlock] = []
        for group in groups {
            guard let kind = group.kind(seenItems: &seenItems) else { continue }
            var text = sanitise(group.text)
            switch kind {
            case .code:
                while text.characters.last == "\n" { text.characters.removeLast() }
            case .rule:
                text = AttributedString()
            default: break
            }
            out.append(MarkdownBlock(id: "b\(out.count)", kind: kind, text: text))
        }
        return out
    }

    /// Images become `[image: alt · url]`; links become their text and ` (url)` unless the text is
    /// the URL. Nothing followable or fetchable is left.
    static func sanitise(_ input: AttributedString) -> AttributedString {
        var text = input
        let images = text.runs[\.imageURL].compactMap { url, range in url.map { ($0, range) } }
        for (url, range) in images.reversed() {
            let alt = String(text[range].characters).replacingOccurrences(of: "\u{FFFC}", with: "")
                .trimmingCharacters(in: .whitespaces)
            text.replaceSubrange(
                range,
                with: AttributedString("[image: \(alt.isEmpty ? "untitled" : alt) · \(url.absoluteString)]")
            )
        }
        let links = text.runs[\.link].compactMap { url, range in url.map { ($0, range) } }
        for (url, range) in links.reversed() {
            let label = String(text[range].characters)
            text[range].link = nil
            if label != url.absoluteString {
                text.insert(AttributedString(" (\(url.absoluteString))"), at: range.upperBound)
            }
        }
        return text
    }

    /// The runs of one block, or of one table.
    private struct Group {
        let identity: Int
        let components: [PresentationIntent.IntentType]
        var text = AttributedString()
        var rows: [(id: Int, cells: [Int: AttributedString])] = []

        mutating func addCell(row: Int, column: Int, _ piece: AttributedString) {
            if rows.last?.id != row { rows.append((row, [:])) }
            rows[rows.count - 1].cells[column, default: AttributedString()].append(piece)
        }

        func kind(seenItems: inout Set<Int>) -> MarkdownBlock.Kind? {
            if !rows.isEmpty {
                return .table(
                    rows.map { row in
                        (0...(row.cells.keys.max() ?? 0)).map {
                            SafeMarkdown.sanitise(row.cells[$0] ?? AttributedString())
                        }
                    }
                )
            }
            guard let leaf = components.first else { return nil }
            switch leaf.kind {
            case .header(let level): return .heading(level)
            case .codeBlock(let language): return .code(language: language)
            case .thematicBreak: return .rule
            default: break
            }
            let items = components.filter { if case .listItem = $0.kind { true } else { false } }
            if let item = items.first, case .listItem(let ordinal) = item.kind {
                let index = components.firstIndex { $0.identity == item.identity }!
                let ordered = components.dropFirst(index + 1).first.map { $0.kind == .orderedList } ?? false
                let first = seenItems.insert(item.identity).inserted
                return .listItem(marker: first ? (ordered ? "\(ordinal)." : "•") : "", depth: items.count)
            }
            if components.contains(where: { $0.kind == .blockQuote }) { return .quote }
            return .paragraph
        }
    }
}
