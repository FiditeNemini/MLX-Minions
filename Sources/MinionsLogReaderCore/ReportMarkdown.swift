import Foundation

/// The block structure of a diagnosis report (headings, paragraphs, list items, fenced code), so
/// the app can render it as Markdown; inline styling is left to `AttributedString(markdown:)`.
/// Deliberately small: the report's sections are fixed (`Diagnosis.systemPrompt`).
public enum ReportMarkdown {
    public enum Block: Equatable, Sendable {
        case heading(level: Int, text: String)
        case paragraph(String)
        case bullet(marker: String, text: String)
        case code(language: String?, text: String)
    }

    public static func blocks(_ text: String) -> [Block] {
        var blocks: [Block] = []
        var paragraph: [String] = []
        var code: (language: String?, lines: [String])?

        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))) }
            paragraph = []
        }

        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if var open = code {
                if line.hasPrefix("```") {
                    blocks.append(.code(language: open.language, text: open.lines.joined(separator: "\n")))
                    code = nil
                } else {
                    open.lines.append(raw)
                    code = open
                }
                continue
            }
            if line.hasPrefix("```") {
                flush()
                let language = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                code = (language.isEmpty ? nil : language, [])
            } else if line.isEmpty {
                flush()
            } else if let level = headingLevel(line) {
                flush()
                blocks.append(
                    .heading(
                        level: level,
                        text: String(line.dropFirst(level)).trimmingCharacters(in: .whitespaces)
                    )
                )
            } else if let item = bullet(line) {
                flush()
                blocks.append(item)
            } else {
                paragraph.append(line)
            }
        }
        if let open = code {
            blocks.append(.code(language: open.language, text: open.lines.joined(separator: "\n")))
        }
        flush()
        return blocks
    }

    static func headingLevel(_ line: String) -> Int? {
        let hashes = line.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes), line.dropFirst(hashes).first == " " else { return nil }
        return hashes
    }

    static func bullet(_ line: String) -> Block? {
        for marker in ["- ", "* ", "+ "] where line.hasPrefix(marker) {
            return .bullet(marker: "•", text: String(line.dropFirst(2)))
        }
        let digits = line.prefix { $0.isNumber }
        if !digits.isEmpty, digits.count <= 3, line.dropFirst(digits.count).hasPrefix(". ") {
            return .bullet(marker: digits + ".", text: String(line.dropFirst(digits.count + 2)))
        }
        return nil
    }
}
