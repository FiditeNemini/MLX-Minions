/// Splits a thinking model's streamed text into reasoning and answer. Qwen3.5's chat template opens
/// `<think>` in the prompt, so output starts inside reasoning and leaves it at `</think>` (or at a
/// tool call). Delimiters may arrive split across chunks, so a possible partial tag is held back.
public struct ReasoningSplitter: Sendable {
    static let open = "<think>"
    static let close = "</think>"

    private var inReasoning: Bool
    private var pending = ""
    private var atAnswerStart = true
    private var atReasoningStart = true

    public init(startsInReasoning: Bool) {
        inReasoning = startsInReasoning
    }

    public mutating func feed(_ chunk: String) -> [GenerationEvent] {
        pending += chunk
        var events: [GenerationEvent] = []
        while true {
            if inReasoning {
                if pending.hasPrefix(Self.open) { pending.removeFirst(Self.open.count) }
                if atReasoningStart {
                    pending = String(pending.drop { $0.isNewline })
                    if pending.isEmpty || Self.open.hasPrefix(pending) { return events }
                    atReasoningStart = false
                }
                if let range = pending.range(of: Self.close) {
                    append(
                        .reasoning(String(pending[..<range.lowerBound]).trimmingTrailingNewlines()),
                        to: &events
                    )
                    pending = String(pending[range.upperBound...])
                    inReasoning = false
                    continue
                }
                let keep = Self.partialSuffix(of: pending, matching: Self.close)
                append(.reasoning(String(pending.dropLast(keep))), to: &events)
                pending = String(pending.suffix(keep))
            } else {
                if atAnswerStart {
                    pending = String(pending.drop { $0.isNewline || $0 == " " })
                    if pending.isEmpty { return events }
                    atAnswerStart = false
                }
                append(.text(pending), to: &events)
                pending = ""
            }
            return events
        }
    }

    /// Flushes anything held back at the end of the stream.
    public mutating func finish() -> [GenerationEvent] {
        defer { pending = "" }
        var events: [GenerationEvent] = []
        append(inReasoning ? .reasoning(pending) : .text(pending), to: &events)
        return events
    }

    private func append(_ event: GenerationEvent, to events: inout [GenerationEvent]) {
        switch event {
        case .reasoning(let s) where s.isEmpty, .text(let s) where s.isEmpty: return
        default: events.append(event)
        }
    }

    /// Length of the longest suffix of `text` that is a proper prefix of `tag`.
    static func partialSuffix(of text: String, matching tag: String) -> Int {
        for length in stride(from: min(tag.count - 1, text.count), to: 0, by: -1)
        where tag.hasPrefix(text.suffix(length)) {
            return length
        }
        return 0
    }
}

extension String {
    fileprivate func trimmingTrailingNewlines() -> String {
        var s = self
        while s.last?.isNewline == true { s.removeLast() }
        return s
    }
}
