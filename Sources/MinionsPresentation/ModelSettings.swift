import Foundation
import MinionsCore
import MinionsEngine

// RT-007 (D-036): what Settings ▸ Models and the Agents page show about models and profiles.

/// The profile editor's fields, as typed. Blank means "the app's default".
public struct ProfileDraft: Equatable, Sendable {
    public var temperature = ""
    public var topP = ""
    public var topK = ""
    public var minP = ""
    public var repetitionPenalty = ""
    public var maxTokens = ""
    /// D-097: nil keeps the model's default.
    public var thinking: Bool?
    public var prompt = ""
    public var note = ""

    public init() {}

    /// Starts from a version's settings (nil: blank).
    public init(_ settings: GenerationSettings?) {
        guard let settings else { return }
        temperature = settings.temperature.map(Self.text) ?? ""
        topP = settings.topP.map(Self.text) ?? ""
        topK = settings.topK.map(String.init) ?? ""
        minP = settings.minP.map(Self.text) ?? ""
        repetitionPenalty = settings.repetitionPenalty.map(Self.text) ?? ""
        maxTokens = settings.maxTokens.map(String.init) ?? ""
        thinking = settings.thinking
        prompt = settings.prompt
    }

    public func settings() throws(ModelProfileError) -> GenerationSettings {
        let s = GenerationSettings(
            temperature: try Self.number(temperature, "Temperature"),
            topP: try Self.number(topP, "Top-p"),
            topK: try Self.whole(topK, "Top-k"),
            minP: try Self.number(minP, "Min-p"),
            repetitionPenalty: try Self.number(repetitionPenalty, "Repetition penalty"),
            maxTokens: try Self.whole(maxTokens, "Maximum tokens"),
            thinking: thinking,
            prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        try s.validate()
        return s
    }

    static func number(_ text: String, _ field: String) throws(ModelProfileError) -> Double? {
        let t = text.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return nil }
        guard let value = Double(t), value.isFinite else { throw .invalid("\(field) isn't a number.") }
        return value
    }

    static func whole(_ text: String, _ field: String) throws(ModelProfileError) -> Int? {
        let t = text.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return nil }
        guard let value = Int(t) else { throw .invalid("\(field) must be a whole number.") }
        return value
    }

    static func text(_ value: Double) -> String {
        var s = String(format: "%.4f", value)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }

    /// Versions of one model and type, newest first.
    public static func history(of model: String, type: TaskType, in all: [ModelProfile]) -> [ModelProfile] {
        all.filter { $0.model == model && $0.taskType == type }.sorted { $0.version > $1.version }
    }

    /// One line for a version: only what it sets.
    public static func summary(_ settings: GenerationSettings?) -> String {
        guard let s = settings else { return "App defaults" }
        var parts: [String] = []
        if let v = s.temperature { parts.append("temperature \(text(v))") }
        if let v = s.topP { parts.append("top-p \(text(v))") }
        if let v = s.topK { parts.append("top-k \(v)") }
        if let v = s.minP { parts.append("min-p \(text(v))") }
        if let v = s.repetitionPenalty { parts.append("repetition \(text(v))") }
        if let v = s.maxTokens { parts.append("max \(v) tokens") }
        if let v = s.thinking { parts.append(v ? "thinking on" : "thinking off") }
        if !s.prompt.isEmpty { parts.append("prompt addition") }
        return parts.isEmpty ? "App defaults" : parts.joined(separator: " · ")
    }
}

/// The Agents page's model picker: the default first, then every installed model; an agent's
/// model that isn't installed stays listed (and warned about) so nothing changes silently.
public struct AgentModelOptions: Equatable, Sendable {
    public struct Item: Equatable, Sendable, Hashable {
        public var label: String
        /// nil: the default model.
        public var value: String?
    }

    public var items: [Item]
    public var warning: String?

    public init(installed: [String], defaultModel: String?, current: String?) {
        let sorted = installed.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        items =
            [Item(label: "Default (\(defaultModel ?? "none installed"))", value: nil)]
            + sorted.map { Item(label: $0, value: $0) }
        if let current, !installed.contains(current) {
            items.append(Item(label: "\(current) (not installed)", value: current))
            warning =
                "\(current) isn't installed: this agent's tasks will fail until it is, or another is chosen."
        } else {
            warning = nil
        }
    }
}

/// One row of Settings ▸ Models.
public struct ModelRow: Equatable, Sendable, Identifiable {
    public var id: String
    public var detail: String

    public init(_ entry: ModelEntry, defaultID: String?) {
        id = entry.id
        var parts = [entry.external.map { "External: " + $0 } ?? ByteText.format(entry.sizeBytes)]
        if entry.isLoaded { parts.append("loaded") }
        if entry.id == defaultID { parts.append("default") }
        detail = parts.joined(separator: " · ")
    }
}

/// Settings ▸ Models ▸ Unload idle models.
public enum IdleUnload: String, CaseIterable, Sendable, Codable {
    case never, fifteenMinutes, oneHour, fourHours

    public var title: String {
        switch self {
        case .never: "Never (only to make room)"
        case .fifteenMinutes: "After 15 minutes"
        case .oneHour: "After 1 hour"
        case .fourHours: "After 4 hours"
        }
    }

    public var duration: Duration? {
        switch self {
        case .never: nil
        case .fifteenMinutes: .seconds(15 * 60)
        case .oneHour: .seconds(3600)
        case .fourHours: .seconds(4 * 3600)
        }
    }
}
