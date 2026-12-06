import Foundation

// RT-007 (D-036): more than one local model. An agent may name its model (nil: the default);
// a task records the model it ran on and the model profile it used, chosen when it first runs.
// Model profiles (behavioural spec: Minions' `ModelProfile`) say how a model is driven for a
// kind of work; they are versioned and never edited.

/// The kind of work a task is. Keys model profiles (and later statistics).
public enum TaskType: String, Codable, CaseIterable, Sendable, Hashable {
    case general, code, research, writing

    public var title: String { rawValue.capitalized }
}

/// How a model is driven: sampling, an output limit and text added to the system prompt. A nil
/// field keeps the app's default.
public struct GenerationSettings: Codable, Hashable, Sendable {
    public var temperature: Double?
    public var topP: Double?
    public var topK: Int?
    public var minP: Double?
    public var repetitionPenalty: Double?
    public var maxTokens: Int?
    /// D-097: whether a thinking model reasons first (the chat template's `enable_thinking`);
    /// nil keeps the model's default. Older profiles have no such field and load as nil.
    public var thinking: Bool?
    /// Added to the system prompt (after the agent's instructions).
    public var prompt: String

    public init(
        temperature: Double? = nil,
        topP: Double? = nil,
        topK: Int? = nil,
        minP: Double? = nil,
        repetitionPenalty: Double? = nil,
        maxTokens: Int? = nil,
        thinking: Bool? = nil,
        prompt: String = ""
    ) {
        self.thinking = thinking
        self.temperature = temperature
        self.topP = topP
        self.topK = topK
        self.minP = minP
        self.repetitionPenalty = repetitionPenalty
        self.maxTokens = maxTokens
        self.prompt = prompt
    }

    public static let maxPromptBytes = 8 * 1024
    public static let maxOutputTokens = 131_072

    /// Every value a sampler can use; anything else is refused with what was wrong.
    public func validate() throws(ModelProfileError) {
        if let t = temperature, !(0...2).contains(t) { throw .invalid("Temperature must be from 0 to 2.") }
        if let p = topP, !(p > 0 && p <= 1) { throw .invalid("Top-p must be above 0 and at most 1.") }
        if let k = topK, !(1...1000).contains(k) { throw .invalid("Top-k must be from 1 to 1000.") }
        if let m = minP, !(m >= 0 && m < 1) { throw .invalid("Min-p must be from 0 to below 1.") }
        if let r = repetitionPenalty, !(r > 0 && r <= 2) {
            throw .invalid("Repetition penalty must be above 0 and at most 2.")
        }
        if let n = maxTokens, !(1...Self.maxOutputTokens).contains(n) {
            throw .invalid("Maximum tokens must be from 1 to \(Self.maxOutputTokens).")
        }
        if prompt.utf8.count > Self.maxPromptBytes {
            throw .invalid("The prompt addition is limited to 8 KiB.")
        }
    }
}

/// One version of how `model` is driven for `taskType`. Saving makes a new version; restoring an
/// old one saves it again as the newest.
public struct ModelProfile: Codable, Hashable, Sendable {
    /// The model's id: its folder name in the models folder.
    public var model: String
    public var taskType: TaskType
    /// 1, 2, 3… per model and type; assigned by the store.
    public var version: Int
    public var settings: GenerationSettings
    /// Why this version exists, shown in the history.
    public var note: String
    public var createdAt: Date

    public init(
        model: String,
        taskType: TaskType,
        version: Int = 0,
        settings: GenerationSettings,
        note: String = "",
        createdAt: Date = Date()
    ) {
        self.model = model
        self.taskType = taskType
        self.version = version
        self.settings = settings
        self.note = note
        self.createdAt = createdAt
    }

    public func validate() throws(ModelProfileError) {
        try ModelID.validate(model)
        if note.utf8.count > 512 { throw .invalid("The note is limited to 512 bytes.") }
        try settings.validate()
    }

    /// The profile a task of `type` on `model` uses: the newest for that type, else the newest
    /// General one, else none (the app's defaults).
    public static func current(
        for model: String,
        type: TaskType,
        in profiles: [ModelProfile]
    ) -> ModelProfile? {
        func newest(_ t: TaskType) -> ModelProfile? {
            profiles.filter { $0.model == model && $0.taskType == t }.max { $0.version < $1.version }
        }
        return newest(type) ?? (type == .general ? nil : newest(.general))
    }
}

public enum ModelProfileError: Error, Equatable, LocalizedError {
    case invalid(String)

    public var errorDescription: String? {
        switch self {
        case .invalid(let why): why
        }
    }
}

/// A model's id is its folder name: one path component, no control characters.
public enum ModelID {
    public static func validate(_ id: String) throws(ModelProfileError) {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == id, id.utf8.count <= 256, id != ".", id != "..",
            !id.contains("/"), !id.hasPrefix("."),
            !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { throw .invalid("A model is named by its folder: one name, up to 256 bytes.") }
    }
}
