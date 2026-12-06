// D-139 (2026-12-07, user: "suggested configurations for models for different purposes"):
// starting points for Settings ▸ Models ▸ Kind of work. Nothing is applied automatically: the
// editor offers them, and the user saves a version (no silent changes to how a model runs).

/// A suggested profile for one model family and kind of work, with where the numbers come from.
public struct RecommendedProfile: Equatable, Sendable {
    public var family: String
    public var settings: GenerationSettings
    /// Shown under the editor, so the user knows how much to trust the numbers.
    public var source: String
}

public enum RecommendedProfiles {
    /// The suggestion for `model` (its folder name) and `type`, or nil for a model we know nothing
    /// about. `contextLimit` (the model's window or its Settings limit) caps the maximum tokens at
    /// half of it, so a long answer still leaves room for the prompt.
    public static func recommendation(
        for model: String,
        type: TaskType,
        contextLimit: Int? = nil
    ) -> RecommendedProfile? {
        let id = model.lowercased()
        guard let family = families.first(where: { f in f.match.contains { id.contains($0) } }),
            var settings = family.settings[type]
        else { return nil }
        if let limit = contextLimit, let n = settings.maxTokens {
            settings.maxTokens = max(1_024, min(n, limit / 2))
        }
        return RecommendedProfile(family: family.name, settings: settings, source: family.source)
    }

    struct Family {
        var name: String
        var match: [String]
        var source: String
        var settings: [TaskType: GenerationSettings]
    }

    /// Qwen's published pattern (Qwen3.5 model cards; Qwen4's generation_config.json and serving
    /// recipes): thinking 1.0 / 0.95 / 20, precise coding 0.6, non-thinking 0.7 / 0.8 / 20. Writing
    /// runs without thinking: prose gains little from it and spends the turn's tokens.
    static func qwen(code: Int, research: Int, writing: Int, name: String, match: [String], source: String)
        -> Family
    {
        Family(
            name: name,
            match: match,
            source: source,
            settings: [
                .general: GenerationSettings(temperature: 1.0, topP: 0.95, topK: 20, minP: 0, thinking: true),
                .code: GenerationSettings(
                    temperature: 0.6,
                    topP: 0.95,
                    topK: 20,
                    minP: 0,
                    maxTokens: code,
                    thinking: true
                ),
                .research: GenerationSettings(
                    temperature: 1.0,
                    topP: 0.95,
                    topK: 20,
                    minP: 0,
                    maxTokens: research,
                    thinking: true
                ),
                .writing: GenerationSettings(
                    temperature: 0.7,
                    topP: 0.8,
                    topK: 20,
                    minP: 0,
                    maxTokens: writing,
                    thinking: false
                ),
            ]
        )
    }

    static let families: [Family] = [
        qwen(
            code: 16_384,
            research: 12_288,
            writing: 12_288,
            name: "Qwen4",
            match: ["qwen4"],
            source:
                "Qwen4's published settings (generation_config and serving recipes); coding follows Qwen3.5/3.6's 0.6. Qwen's presence penalty 1.5 isn't available here yet."
        ),
        qwen(
            code: 8_192,
            research: 8_192,
            writing: 8_192,
            name: "Qwen3.5",
            match: ["qwen3.5", "qwen3_5"],
            source:
                "Qwen3.5's model-card settings; shorter answers suit a 4B model. Qwen's presence penalty 1.5 isn't available here yet."
        ),
        Family(
            name: "Inkling 2",
            match: ["inkling"],
            source:
                "Only temperature 1.0 is published (generation_config); the rest is a starting point. Tune with the Tuner.",
            settings: [
                .general: GenerationSettings(temperature: 1.0, topP: 0.95),
                .code: GenerationSettings(temperature: 0.6, topP: 0.95, maxTokens: 16_384),
                .research: GenerationSettings(temperature: 1.0, topP: 0.95, maxTokens: 12_288),
                .writing: GenerationSettings(temperature: 1.0, topP: 0.95, maxTokens: 12_288),
            ]
        ),
        Family(
            name: "Ornith",
            match: ["ornith"],
            source: "No published settings; common defaults for a 9B model. Tune with the Tuner.",
            settings: [
                .general: GenerationSettings(temperature: 0.7, topP: 0.9),
                .code: GenerationSettings(temperature: 0.4, topP: 0.9, maxTokens: 8_192),
                .research: GenerationSettings(temperature: 0.7, topP: 0.9, maxTokens: 8_192),
                .writing: GenerationSettings(temperature: 0.9, topP: 0.95, maxTokens: 8_192),
            ]
        ),
    ]
}
