import Foundation
import MLX
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import MLXVLM
import MinionsCore
import MinionsEngine
import Tokenizers

/// Qwen3.5 (or any mlx-swift-lm LLM) loaded once from a local folder and shared by every caller.
/// Generations run one at a time: `ModelSlot` serialises them, so concurrent agents queue instead
/// of contending for the GPU. Cancelling the consuming task stops generation.
public final class MLXChatModel: ChatModel {
    public let directory: URL
    let slot: ModelSlot

    /// `gate`: shared by every model of a library so only one generation uses the GPU at a time.
    /// `beforeLoad`: runs (holding the gate) before the weights load; the library makes room there.
    /// `promptCacheBytes`: memory for prompt caches kept between turns (D-068); 0 keeps none.
    public init(
        directory: URL,
        gate: SingleFlight = SingleFlight(),
        promptCacheBytes: Int = 0,
        depthLoop: @escaping @Sendable () -> DepthLoop.Choice? = { nil },
        beforeLoad: (@Sendable () async throws -> Void)? = nil
    ) {
        self.directory = directory
        self.slot = ModelSlot(
            directory: directory,
            gate: gate,
            promptCache: PromptCacheStore(budget: promptCacheBytes),
            depthLoop: depthLoop,
            beforeLoad: beforeLoad
        )
    }

    /// D-068: change the prompt-cache memory; 0 forgets everything kept and keeps nothing.
    public func setPromptCacheBytes(_ bytes: Int) {
        slot.promptCache.setBudget(bytes)
    }

    /// Forgets every kept prompt cache (checks only; unloading also clears them).
    public func clearPromptCache() { slot.promptCache.clear() }

    /// Prompts seen, how many started from a kept prefix, and tokens reused (for checks).
    public var promptCacheStats: (prompts: Int, hits: Int, reusedTokens: Int, promptTokens: Int) {
        let stats = slot.promptCache.stats
        return (stats.prompts, stats.hits, stats.reusedTokens, stats.promptTokens)
    }

    /// Drops the weights; the next generation loads them again.
    public func unload() async { await slot.unload() }
    public func setParallel(_ n: Int) { slot.gate.setLimit(n) }
    /// Generations running on this model now.
    public var generating: Int { slot.gate.inUse }
    public func isLoaded() async -> Bool { await slot.isLoaded }

    public var modelName: String { directory.lastPathComponent }

    /// D-140 (experimental, bench only): load Qwen4 through our own forward (MLXVLM) and run its
    /// core layers `passes` times with the recurrent-depth sidecar in `folder` (1: stock, but on the
    /// same forward, for a fair baseline). Call before the first load.
    public func useDepthLoop(folder: URL, passes: Int) async {
        await slot.setDepthLoop(DepthLoop.Choice(folder: folder, passes: passes))
    }

    /// Loads the weights now instead of on the first request (for `smoke`, `ask` and app launch).
    public func load() async throws {
        _ = try await slot.container()
    }

    public func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        let slot = self.slot
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    // One shared default stream: a stream per generation was measured slower
                    // (D-037: 0.53x across three models, 1.00x on one).
                    try await slot.run(request) { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// D-038: a prefilled row on its way to the batch driver (only handed across once).
private struct SendableJoin: @unchecked Sendable {
    let cache: [KVCache]
    let fed: Int
    let handler: TextToolTokenLoopHandler
}

/// Owns the loaded model and the single-flight queue (RT-001).
actor ModelSlot {
    let directory: URL
    private var loaded: ModelContainer?
    /// rt-006: `loaded` came through MLXVLM (it can see images; its Qwen3.5 class can't continue
    /// our kept prompt caches, so they are not reused while it is loaded this way).
    private var loadedVision = false
    /// The load in progress, shared by every caller that arrives during it (D-037).
    private var loading: Task<(ModelContainer, Bool), Error>?
    /// Up to `gate.limit` generations at once on this model (D-037; mlx-swift-lm holds the model
    /// exclusively only for prefill, and mlx-swift serialises GPU evaluation). A slot is held until
    /// its generation task has stopped, not just until the stream ends.
    let gate: SingleFlight
    let beforeLoad: (@Sendable () async throws -> Void)?
    /// D-140/D-141: the recurrent-depth loop to apply, read each time the weights load (so a
    /// change in Settings applies at the next load). Set, the model loads through MLXVLM.
    private var depthLoop: @Sendable () -> DepthLoop.Choice?
    /// The loop the loaded weights run with (nil: stock).
    private(set) var loadedDepth: DepthLoop.Choice?
    /// D-068: prompt caches kept between turns on this model.
    nonisolated let promptCache: PromptCacheStore
    /// D-038 (trial/batching): text generations decode together when the loaded model batches.
    private(set) var batchDriver: BatchDriver?
    /// The loaded model's prompt caches can be continued (text-only load, or our Qwen4 forward).
    private var cachesReusable = true

    init(
        directory: URL,
        gate: SingleFlight,
        promptCache: PromptCacheStore,
        depthLoop: @escaping @Sendable () -> DepthLoop.Choice?,
        beforeLoad: (@Sendable () async throws -> Void)?
    ) {
        self.directory = directory
        self.gate = gate
        self.promptCache = promptCache
        self.depthLoop = depthLoop
        self.beforeLoad = beforeLoad
    }

    var isLoaded: Bool { loaded != nil }

    /// Bench: a fixed loop, whatever Settings say.
    func setDepthLoop(_ choice: DepthLoop.Choice) {
        depthLoop = { choice }
    }

    func unload() {
        guard loaded != nil, loading == nil else { return }
        loaded = nil
        loadedVision = false
        loadedDepth = nil
        batchDriver = nil
        promptCache.clear()
        // The container's arrays go with it; hand the freed buffers back to the system.
        MLX.GPU.clearCache()
        log.info("unloaded model \(self.directory.lastPathComponent, privacy: .public)")
    }

    /// The model, loaded text-only (fast, prompt caches reused) unless `vision` is asked for:
    /// then it is (re)loaded through MLXVLM and stays so until unloaded. A depth loop (D-141) is
    /// read only when the weights load, and also needs MLXVLM (our Qwen4 forward).
    func container(vision: Bool = false) async throws -> ModelContainer {
        if let loaded, !vision || loadedVision { return loaded }
        if let loading { _ = try? await loading.value }
        if let loaded, !vision || loadedVision { return loaded }
        if vision, loaded != nil {
            log.info("reloading \(self.directory.lastPathComponent, privacy: .public) with its vision tower")
            loaded = nil
            batchDriver = nil
            promptCache.clear()
            MLX.GPU.clearCache()
        }
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("config.json").path)
        else {
            throw MinionsError.modelUnavailable("no config.json in \(directory.lastPathComponent)")
        }
        let directory = directory
        let beforeLoad = beforeLoad
        let depth = depthLoop()
        let task = Task {
            try await beforeLoad?()
            await ModelTypes.register()
            log.info("loading model \(directory.lastPathComponent, privacy: .public)")
            let started = Date()
            // rt-006 (D-076): a model with a vision tower MLXVLM knows loads through MLXVLM so it
            // can see images; its text output is the same as the text-only load (check-vision
            // --compare-text, 26 Nov, 4B and 9B).
            // D-138: a model only MLXVLM knows (Inkling 2, `inkling2_loop`) has no text-only
            // loader; it loads through MLXVLM even for text, and then counts as a vision load.
            if !vision && depth == nil {
                do {
                    let container = try await LLMModelFactory.shared.loadContainer(
                        from: directory,
                        using: CompatTokenizerLoader()
                    )
                    let seconds = Date().timeIntervalSince(started)
                    log.info("model loaded in \(seconds, format: .fixed(precision: 1))s")
                    return (container, false)
                } catch ModelFactoryError.unsupportedModelType(let type) {
                    log.info("\(type, privacy: .public) has no text-only loader; loading it through MLXVLM")
                }
            }
            let container = try await VLMModelFactory.shared.loadContainer(
                from: directory,
                using: CompatTokenizerLoader()
            )
            if let depth {
                try await Self.applyDepthLoop(depth, to: container, model: directory)
            }
            log.info("model loaded in \(Date().timeIntervalSince(started), format: .fixed(precision: 1))s")
            return (container, true)
        }
        loading = task
        defer { loading = nil }
        let (container, viaVLM) = try await task.value
        loaded = container
        loadedVision = viaVLM
        loadedDepth = depth
        // D-038: our Qwen4 forward continues prompt caches and batches text; with a depth loop
        // it runs alone (the loop's extra cache slots are not batched).
        let configData = try? Data(contentsOf: directory.appendingPathComponent("config.json"))
        let bytesPerToken = configData.flatMap { KVCacheEstimate.bytesPerToken(config: $0) } ?? 0
        let (reusable, driver) = await container.perform { context -> (Bool, BatchDriver?) in
            let ours = context.model is Qwen4VLModel
            let reusable = !viaVLM || ours
            // Inkling 2 (MLXVLM only) batches by rows (D-038 trial); its prompt caches are
            // still not continued.
            guard depth == nil || depth!.passes <= 1, BatchDriver.supports(context.model),
                !viaVLM || ours || context.model is Inkling2
            else { return (reusable, nil) }
            var stops = context.configuration.eosTokenIds
            if let eos = context.tokenizer.eosTokenId { stops.insert(eos) }
            for token in context.configuration.extraEOSTokens {
                if let id = context.tokenizer.convertTokenToId(token) { stops.insert(id) }
            }
            if let unknown = context.tokenizer.unknownTokenId { stops.insert(unknown) }
            stops.formUnion(
                TextToolTokenLoopHandler(
                    tokenizer: context.tokenizer,
                    format: context.configuration.toolCallFormat ?? .json
                ).additionalStopTokenIDs
            )
            return (
                reusable, BatchDriver(model: context.model, stopTokens: stops, bytesPerToken: bytesPerToken)
            )
        }
        cachesReusable = reusable
        batchDriver = driver
        if driver != nil {
            log.info(
                "\(self.directory.lastPathComponent, privacy: .public) decodes text generations in batches"
            )
        }
        return container
    }

    private static func applyDepthLoop(
        _ loop: DepthLoop.Choice,
        to container: ModelContainer,
        model directory: URL
    ) async throws {
        try await container.perform { context in
            guard let model = context.model as? Qwen4VLModel else {
                throw Qwen4LoopAdapter.LoadError(
                    "\(directory.lastPathComponent) isn't a Qwen4 (qwen4_moe) model"
                )
            }
            let shape = model.loopShape
            let adapter = try Qwen4LoopAdapter(
                folder: loop.folder,
                hcCount: shape.hcCount,
                hiddenSize: shape.hiddenSize,
                layerCount: shape.layers
            )
            try model.setLoop(loop.passes > 1 ? adapter : nil, passes: loop.passes)
        }
        log.info(
            "depth loop: \(loop.passes, privacy: .public) pass(es) from \(loop.folder.lastPathComponent, privacy: .public)"
        )
    }

    func run(_ request: GenerationRequest, emit: @Sendable (GenerationEvent) -> Void) async throws {
        // Another generation holds the model: say so once, then queue (RT-001, OB-001).
        if gate.isBusy { emit(.waitingForModel) }
        try await gate.acquire()
        defer { gate.release() }

        let wantsVision = request.messages.contains { !$0.images.isEmpty }
        if wantsVision, !VisionCheck.isVisionCapable(directory) {
            throw MinionsError.modelUnavailable(
                "\(directory.lastPathComponent) can't see images. Choose a model that can (Qwen3.5 and Inkling 2 MLX models can) for this agent."
            )
        }
        let container = try await container(vision: wantsVision)
        let tools = try request.tools.map(Self.toolSchema)
        // `enable_thinking` is read by the chat template; nil leaves the template's default.
        let input = UserInput(
            chat: request.messages.map(Self.chatMessage),
            tools: tools.isEmpty ? nil : tools,
            additionalContext: request.enableThinking.map { ["enable_thinking": $0] }
        )
        let sampling = request.sampling.clamped
        var parameters = GenerateParameters(
            maxTokens: request.maxTokens,
            temperature: Float(request.temperature),
            topP: sampling.topP.map(Float.init) ?? 1.0,
            topK: sampling.topK ?? 0,
            minP: sampling.minP.map(Float.init) ?? 0.0,
            repetitionPenalty: sampling.repetitionPenalty.map(Float.init)
        )
        // D-068: fixed 512-token prefill chunks from position 0 (not the library's default
        // "balanced" split, whose boundaries move with the prompt's length), so a prompt that
        // starts from a kept prefix is computed exactly as a cold one: same output either way.
        parameters.prefill = PrefillParameters(stepSize: PromptCacheStore.step, chunking: .remainder)
        let settings = parameters

        let lmInput = try await container.prepare(input: input)
        let toolSchemas = tools.isEmpty ? nil : tools
        // D-068: a text-only prompt may start from a kept prefix (exact token match only).
        let store = promptCache
        let reusable =
            store.isEnabled && cachesReusable && lmInput.image == nil && lmInput.video == nil
            && lmInput.audio == nil
            && lmInput.text.mask == nil
        let tokens: [Int] = reusable ? lmInput.text.tokens.asArray(Int.self) : []
        let promptStart = Date()
        let textOnly =
            lmInput.image == nil && lmInput.video == nil && lmInput.audio == nil
            && lmInput.text.mask == nil
        if let driver = batchDriver, textOnly, gate.limit > 1,
            let batched = try await Self.joinBatch(
                driver,
                container: container,
                lmInput: lmInput,
                request: request,
                settings: settings,
                tools: toolSchemas,
                store: reusable ? store : nil
            )
        {
            try await consume(
                batched.events,
                request: request,
                generation: Task {
                    await withTaskCancellationHandler {
                        _ = await batched.outcome.value
                    } onCancel: {
                        driver.cancel(batched.ticket)
                    }
                },
                emit: emit
            ) { [promptTokens = lmInput.text.tokens.size] in
                let outcome = await batched.outcome.value
                if let error = outcome.error { throw error }
                return .finished(
                    GenerationStats(
                        promptTokens: promptTokens,
                        completionTokens: outcome.completionTokens,
                        promptSeconds: batched.promptSeconds,
                        decodeSeconds: outcome.decodeSeconds
                    )
                )
            }
            _ = promptStart
            return
        }
        // generateTask, not container.generate: it also returns the task doing the GPU work.
        let (stream, generation) = try await container.perform(nonSendable: lmInput) {
            context,
            lmInput in
            let iterator: TokenIterator
            if reusable, let prepared = try store.prepare(tokens, context: context, parameters: settings) {
                iterator = try TokenIterator(
                    input: LMInput(tokens: MLXArray(Array(tokens[prepared.fed...]))),
                    model: context.model,
                    cache: prepared.cache,
                    parameters: settings
                )
            } else {
                iterator = try TokenIterator(input: lmInput, model: context.model, parameters: settings)
            }
            let (stream, task) = MLXLMCommon.generateTask(
                promptTokenCount: lmInput.text.tokens.size,
                modelConfiguration: context.configuration,
                tokenizer: context.tokenizer,
                iterator: iterator,
                tools: toolSchemas,
                toolCallPolicy: settings.toolCallPolicy
            )
            return (stream, task)
        }
        try await consume(stream, request: request, generation: generation, emit: emit) { nil }
    }

    /// The events of one generation's stream, as `GenerationEvent`s: reasoning split, tool calls
    /// (repaired once), and the finishing stats (from `.info`, or `finished()` for a batch row).
    private func consume(
        _ stream: AsyncStream<Generation>,
        request: GenerationRequest,
        generation: Task<Void, Never>,
        emit: @Sendable (GenerationEvent) -> Void,
        finished finishedRow: () async throws -> GenerationEvent?
    ) async throws {
        var calls = 0
        // With thinking off the template closes the think block itself, so output starts as answer.
        var splitter = ReasoningSplitter(startsInReasoning: thinks && request.enableThinking != false)
        // mlx-swift-lm 3.33 sometimes splits reasoning itself (`.reasoning`, delimiters removed),
        // but not when the chat template already opened `<think>` in the prompt (our Qwen3.5
        // templates): then the raw text, `</think>` included, comes as chunks. So our splitter
        // runs until the library sends reasoning of its own; after that chunks are the answer.
        var librarySplits = false
        var finished: GenerationEvent?
        for await event in stream {
            if Task.isCancelled { break }
            switch event {
            case .chunk(let text):
                if librarySplits { emit(.text(text)) } else { splitter.feed(text).forEach(emit) }
            case .reasoning(let text):
                librarySplits = true
                emit(.reasoning(text))
            case .steering:
                break
            case .toolCall(let call):
                calls += 1
                emit(.toolCall(Self.toolCall(call, index: calls)))
            case .rejectedToolCall(let rejected):
                // The raw text may hold argument values: never logged, only re-read.
                switch Self.repair(rejected, tools: request.tools) {
                case .success(let repaired):
                    calls += 1
                    log.info("repaired a rejected tool call (\(rejected.reason.rawValue, privacy: .public))")
                    emit(
                        .toolCall(
                            MinionsCore.ToolCall(
                                id: rejected.callID ?? "call_\(calls)",
                                name: repaired.name,
                                argumentsJSON: repaired.argumentsJSON
                            )
                        )
                    )
                case .failure(let failure):
                    log.info(
                        "unreadable tool call (\(rejected.reason.rawValue, privacy: .public)): \(failure.reason, privacy: .private)"
                    )
                    emit(.malformedToolCall(reason: failure.reason))
                }
            case .info(let info):
                log.info(
                    "generated \(info.generationTokenCount) tokens at \(info.tokensPerSecond, format: .fixed(precision: 1)) tok/s"
                )
                // mlx-swift-lm reports completion before trailing tool calls; `.finished` goes last.
                finished = .finished(
                    GenerationStats(
                        promptTokens: info.promptTokenCount,
                        completionTokens: info.generationTokenCount,
                        promptSeconds: info.promptTime,
                        decodeSeconds: info.generateTime
                    )
                )
            }
        }
        // Ending the stream early cancels the task; it checks before each token, so it stops
        // within one step. Wait for it before the next caller gets the GPU.
        if Task.isCancelled { generation.cancel() }
        await generation.value
        try Task.checkCancellation()
        splitter.finish().forEach(emit)
        if let row = try await finishedRow() { finished = row }
        if let finished { emit(finished) }
    }

    /// D-038: prefills `lmInput` on its own (prompt cache as on the single path, then up to its
    /// last 512-token boundary, so one row computes exactly what the single path would) and
    /// joins the batch with the rest. Nil: nothing left to feed (the single path takes it).
    private static func joinBatch(
        _ driver: BatchDriver,
        container: ModelContainer,
        lmInput: LMInput,
        request: GenerationRequest,
        settings: GenerateParameters,
        tools: [MLXLMCommon.ToolSpec]?,
        store: PromptCacheStore?
    ) async throws -> (
        events: AsyncStream<Generation>, ticket: Int, outcome: Task<BatchDriver.Outcome, Never>,
        promptSeconds: Double
    )? {
        let started = Date()
        let tokens = lmInput.text.tokens.asArray(Int.self)
        let joined = try await container.perform { context -> SendableJoin? in
            var cache: [KVCache]
            var fed: Int
            if let store, let prepared = try store.prepare(tokens, context: context, parameters: settings) {
                cache = prepared.cache
                fed = prepared.fed
            } else {
                cache = try context.model.newCache(parameters: settings)
                fed = 0
            }
            guard fed < tokens.count else { return nil }
            let target = ((tokens.count - 1) / PromptCacheStore.step) * PromptCacheStore.step
            if target > fed {
                PromptCacheStore.prefill(tokens[fed..<target], into: &cache, model: context.model)
                fed = target
            }
            let handler = TextToolTokenLoopHandler(
                tokenizer: context.tokenizer,
                stopStrings: context.configuration.effectiveStopStrings,
                format: context.configuration.toolCallFormat ?? .json,
                tools: tools,
                toolCallPolicy: settings.toolCallPolicy,
                reasoning: context.configuration.reasoningConfig.map { (config: $0, primedInside: false) }
            )
            return SendableJoin(cache: cache, fed: fed, handler: handler)
        }
        guard let joined else { return nil }
        let promptSeconds = Date().timeIntervalSince(started)
        let row = driver.submit(
            prompt: Array(tokens[joined.fed...]),
            cache: joined.cache,
            cachedTokens: joined.fed,
            maxTokens: max(1, request.maxTokens ?? (1 << 30)),
            sampler: settings.sampler(),
            processor: settings.processor(),
            handler: joined.handler
        )
        return (row.events, row.ticket, row.outcome, promptSeconds)
    }

    /// tool-call-repair: the library's rejection gets one tolerant, schema-checked re-read.
    static func repair(
        _ rejected: RejectedToolCall,
        tools: [MinionsCore.ToolSpec]
    ) -> Result<ToolCallRepair.Repaired, ToolCallRepair.Failure> {
        if rejected.reason == .resourceLimitExceeded || rejected.isPreviewTruncated {
            return .failure(ToolCallRepair.Failure(reason: "the tool call is too long to repair"))
        }
        return ToolCallRepair.repair(rejected.rawTextPreview, tools: tools)
    }

    /// Thinking models open `<think>` from the chat template, so their output starts in reasoning.
    private lazy var thinks: Bool = {
        let template = directory.appendingPathComponent("chat_template.jinja")
        let config = directory.appendingPathComponent("tokenizer_config.json")
        let text =
            (try? String(contentsOf: template, encoding: .utf8))
            ?? (try? String(contentsOf: config, encoding: .utf8)) ?? ""
        return text.contains("<think>")
    }()

    // MARK: Mapping between Minions types and MLXLMCommon

    static func chatMessage(_ message: ChatMessage) -> Chat.Message {
        switch message.role {
        case .system: .system(message.content)
        case .user: .user(message.content, images: message.images.map { .url($0.file) })
        case .assistant:
            .assistant(
                message.content,
                toolCalls: message.toolCalls.isEmpty ? nil : message.toolCalls.map(Self.templateToolCall)
            )
        case .tool: .tool(message.content, id: message.toolCallID)
        }
    }

    /// A stored call → the structured call the chat template renders as a tool-call turn. The
    /// arguments were checked to be a JSON object before the call ran; anything else renders empty.
    static func templateToolCall(_ call: MinionsCore.ToolCall) -> MLXLMCommon.ToolCall {
        let object =
            (try? JSONSerialization.jsonObject(with: Data(call.argumentsJSON.utf8))) as? [String: Any]
        let arguments = (object ?? [:]).mapValues { sendable($0) }
        return MLXLMCommon.ToolCall(function: .init(name: call.name, arguments: arguments), id: call.id)
    }

    /// Our tool contract → the OpenAI-style function schema the chat template renders.
    static func toolSchema(_ tool: MinionsCore.ToolSpec) throws -> MLXLMCommon.ToolSpec {
        let object = try JSONSerialization.jsonObject(with: Data(tool.parametersJSONSchema.utf8))
        return [
            "type": "function",
            "function": [
                "name": tool.name,
                "description": tool.description,
                "parameters": sendable(object),
            ] as [String: any Sendable],
        ]
    }

    static func toolCall(_ call: MLXLMCommon.ToolCall, index: Int) -> MinionsCore.ToolCall {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let arguments =
            (try? encoder.encode(call.function.arguments)).flatMap { String(data: $0, encoding: .utf8) }
            ?? "{}"
        return MinionsCore.ToolCall(
            id: call.id ?? "call_\(index)",
            name: call.function.name,
            argumentsJSON: arguments
        )
    }

    /// JSONSerialization output → values that are `Sendable` for the template renderer.
    static func sendable(_ value: Any) -> any Sendable {
        switch value {
        case let dict as [String: Any]: dict.mapValues { sendable($0) }
        case let array as [Any]: array.map { sendable($0) }
        case let number as NSNumber:
            // Whole numbers stay integers, so the model reads `"limit": 5`, not `5.0`.
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                number.boolValue
            } else if CFNumberIsFloatType(number) {
                number.doubleValue
            } else {
                number.intValue
            }
        case let string as String: string
        default: String(describing: value)
        }
    }
}
