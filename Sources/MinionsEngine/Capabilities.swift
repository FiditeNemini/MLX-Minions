import Foundation
import MinionsCore

/// One request to the language model: the conversation plus the tools this task may use.
public struct GenerationRequest: Sendable {
    public var messages: [ChatMessage]
    public var tools: [ToolSpec]
    public var maxTokens: Int
    public var temperature: Double
    /// Further sampling for this one generation; nil fields keep the backend's defaults.
    public var sampling: Sampling
    /// Thinking models only: `false` asks the chat template to skip reasoning for this step, `nil`
    /// leaves the template's default.
    public var enableThinking: Bool?
    /// RT-007: which installed model answers (its id); nil uses the backend's default.
    public var modelID: String?

    public init(
        messages: [ChatMessage],
        tools: [ToolSpec] = [],
        maxTokens: Int = 2048,
        temperature: Double = 0.6,
        sampling: Sampling = Sampling(),
        enableThinking: Bool? = nil,
        modelID: String? = nil
    ) {
        self.modelID = modelID
        self.messages = messages
        self.tools = tools
        self.maxTokens = maxTokens
        self.temperature = temperature
        self.sampling = sampling
        self.enableThinking = enableThinking
    }
}

/// Sampling beyond temperature, set per generation. Out-of-range values are ignored by `clamped`.
public struct Sampling: Sendable, Equatable, Codable {
    public var topP: Double?
    public var topK: Int?
    public var minP: Double?
    public var repetitionPenalty: Double?

    public init(topP: Double? = nil, topK: Int? = nil, minP: Double? = nil, repetitionPenalty: Double? = nil)
    {
        self.topP = topP
        self.topK = topK
        self.minP = minP
        self.repetitionPenalty = repetitionPenalty
    }

    /// Only values a sampler can use: 0 < topP <= 1, topK > 0, 0 <= minP < 1, 0 < penalty <= 2.
    public var clamped: Sampling {
        Sampling(
            topP: topP.flatMap { $0 > 0 && $0 <= 1 ? $0 : nil },
            topK: topK.flatMap { $0 > 0 ? $0 : nil },
            minP: minP.flatMap { $0 >= 0 && $0 < 1 ? $0 : nil },
            repetitionPenalty: repetitionPenalty.flatMap { $0 > 0 && $0 <= 2 ? $0 : nil }
        )
    }
}

/// What a streamed generation yields.
public enum GenerationEvent: Sendable, Equatable {
    /// The model's visible answer.
    case text(String)
    /// Thinking-model reasoning (between `<think>` and `</think>`): shown apart, never as the answer.
    case reasoning(String)
    case toolCall(ToolCall)
    /// The model tried to call a tool but the call could not be read, even after repair
    /// (`ToolCallRepair`). `reason` names tools and arguments only, never values.
    case malformedToolCall(reason: String)
    /// The model is busy with another generation and this one is queued behind it. Sent at most
    /// once, before any output; the next event means the generation has the model.
    case waitingForModel
    /// Always the last event.
    case finished(GenerationStats)
}

/// Token counts and the backend's own timings for one generation. Times are nil when the backend
/// doesn't report them; callers then fall back to the wall clock.
public struct GenerationStats: Sendable, Equatable, Codable {
    public var promptTokens: Int
    public var completionTokens: Int
    /// Prefill time.
    public var promptSeconds: Double?
    /// Decode time: completion tokens per decode second is the model's throughput.
    public var decodeSeconds: Double?

    public init(
        promptTokens: Int,
        completionTokens: Int,
        promptSeconds: Double? = nil,
        decodeSeconds: Double? = nil
    ) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.promptSeconds = promptSeconds
        self.decodeSeconds = decodeSeconds
    }
}

/// The in-process model (MLX in MinionsMLX). One generation at a time per loaded model; callers
/// queue behind it. Cancelling the consuming task stops generation.
public protocol ChatModel: Sendable {
    var modelName: String { get }
    func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error>
    /// RT-008: the context window, in tokens, of the model `modelID` names (nil: the default),
    /// or nil when unknown; nil turns compaction off for tasks on that model.
    func contextWindow(for modelID: String?) async -> Int?
}

extension ChatModel {
    public func contextWindow(for modelID: String?) async -> Int? { nil }
}
