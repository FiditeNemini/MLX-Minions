import Foundation

// SE-006 slice 3 (D-099) and SE-001c consolidation (D-100).

/// A passage of the in-app guide (`search_help`). The engine doesn't own the guide: the front-end
/// passes a searcher (the Help corpus), so the Improver's proposals can match what the app does.
public struct HelpPassage: Sendable, Hashable {
    public let title: String
    public let text: String

    public init(title: String, text: String) {
        self.title = title
        self.text = text
    }
}

public protocol HelpSearching: Sendable {
    func search(_ query: String, limit: Int) -> [HelpPassage]
}

/// A Feedback report the user chose to share with the Improver ("Let the Improver read this").
/// Nothing else the user writes reaches it.
public struct FeedbackNote: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    /// "Bug", "Idea"…: the Feedback form's kind.
    public var kind: String
    public var text: String
    public var createdAt: Date

    public static let maxBytes = 8 * 1024

    public init(id: UUID = UUID(), kind: String, text: String, createdAt: Date = Date()) {
        self.id = id
        self.kind = kind
        self.text = text
        self.createdAt = createdAt
    }
}

public enum LessonStatus: String, Codable, CaseIterable, Sendable {
    case proposed, kept, discarded
}

/// D-100: one short lesson condensed from a scope's improvement memory. Drafted by the model,
/// kept or discarded by the user; only kept lessons reach a proposer's digest.
public struct ImprovementLesson: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var scope: ImprovementScope
    public var text: String
    /// The root causes it condenses (as the memory names them).
    public var causes: [String]
    public var status: LessonStatus
    public var createdAt: Date

    public static let maxTextBytes = 300

    public init(
        id: UUID = UUID(),
        scope: ImprovementScope,
        text: String,
        causes: [String],
        status: LessonStatus = .proposed,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.scope = scope
        self.text = text
        self.causes = causes
        self.status = status
        self.createdAt = createdAt
    }
}

/// A lesson as drafted, before it has a scope.
public struct DraftedLesson: Sendable, Hashable {
    public let text: String
    public let causes: [String]
}

public enum LessonDraft {
    public static let maxLessons = 5

    /// The model's reply `{"lessons": [{"lesson": "...", "causes": [numbers]}]}` → at most
    /// `maxLessons` non-empty lessons, each cut to `ImprovementLesson.maxTextBytes`; cause numbers
    /// refer to `causes` (1-based), unknown ones are dropped, and a lesson citing none is dropped
    /// (D-100: by code, so a ruled-out cause can't become advice). Anything else gives none.
    public static func parse(_ reply: String, causes: [String]) -> [DraftedLesson] {
        guard let object = ToolCallRepair.lenientObject(reply), let list = object["lessons"] as? [Any] else {
            return []
        }
        var out: [DraftedLesson] = []
        for item in list {
            guard out.count < maxLessons, let entry = item as? [String: Any],
                let raw = entry["lesson"] as? String
            else { continue }
            let flat = raw.split(whereSeparator: \.isNewline).joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            guard !flat.isEmpty else { continue }
            let numbers = (entry["causes"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue } ?? []
            let named = numbers.filter { (1...max(1, causes.count)).contains($0) && $0 <= causes.count }
                .map { causes[$0 - 1] }
            guard !named.isEmpty else { continue }
            out.append(DraftedLesson(text: clip(flat, ImprovementLesson.maxTextBytes), causes: named))
        }
        return out
    }

    static func clip(_ text: String, _ bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        var out = ""
        for ch in text {
            if out.utf8.count + String(ch).utf8.count > bytes - 3 { break }
            out.append(ch)
        }
        return out + "…"
    }

    static let instructions = """
        You condense an agent's improvement records into a few short lessons for whoever next \
        tries to improve it. Each lesson is one sentence of at most 40 words that says what \
        works or doesn't for this agent and why, grounded in the records: a change the user \
        accepted, a change that did not help, a cause that keeps coming back. A cause marked \
        (refuted) did not explain the failures: never turn it or its changes into advice; at \
        most say that it didn't help. Only a change the user accepted, or one that raised the \
        score, may become a "do this" lesson. Don't invent anything the records don't show, and \
        don't repeat a lesson. Reply with JSON only: \
        {"lessons": [{"lesson": "...", "causes": [numbers of the causes it draws on]}]}, at most \
        five lessons, most useful first.
        """
}
