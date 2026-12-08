import Foundation
import MLX
import MinionsCore
import MinionsEngine
import Synchronization

/// What the library loads and unloads: an MLX model in process, or a GGUF model on its own
/// llama-server (llama-engine, D-039).
protocol LibraryModel: ChatModel {
    func load() async throws
    func unload() async
    var generating: Int { get }
    func setParallel(_ n: Int)
    func setPromptCacheBytes(_ bytes: Int)
}

extension MLXChatModel: LibraryModel {}

/// Every MLX model in one models folder (RT-007, D-036), and GGUF models beside them (D-039). Each generation goes to the model its
/// request names (`modelID`, nil: the default). Models load on first use and stay loaded while
/// memory allows: a load that doesn't fit beside the others unloads the least recently used
/// first, and one bigger than the GPU's working set is refused with the numbers. One generation
/// uses the GPU at a time across all models (the shared gate). A new folder in the models folder
/// is available at once: nothing is cached about what is installed.
public final class MLXModelLibrary: ChatModel, ModelCatalog {
    /// D-101: an external engine's API key by its folder name (set by the app from the
    /// Keychain). Default: none.
    public nonisolated(unsafe) var engineKeys: @Sendable (String) async -> String? = { _ in nil }
    public let root: URL
    /// Serialises loads, the memory decisions before them, and the idle sweep (D-037).
    private let loadGate = SingleFlight()
    private let state: Mutex<State>
    /// The GPU's working set in bytes (`GPU.deviceInfo().maxRecommendedWorkingSetSize`).
    public let budget: Int64

    private struct State {
        var defaultID: String?
        var models: [String: any LibraryModel] = [:]
        var lastUsed: [String: Date] = [:]
        var loaded: Set<String> = []
        var idleUnload: Duration?
        var parallel: Int
        /// D-068: memory per loaded model for prompt caches kept between turns.
        var promptCacheBytes: Int = MLXModelLibrary.defaultPromptCacheBytes
        /// D-081: the user's per-model context limits (tokens), by model id.
        var contextLimits: [String: Int] = [:]
        /// D-141: the user's depth loop per model id (2 or 3 passes; absent: off).
        var depthLoops: [String: Int] = [:]
    }

    /// D-141 (experimental): run a model's middle layers 2 or 3 times per token with its sidecar
    /// (`loops/default_t<N>` in the model folder). Read when the weights load, so a change
    /// applies at the model's next load; nothing reloads here.
    public func setDepthLoops(_ choices: [String: Int]) {
        state.withLock { $0.depthLoops = DepthLoop.sanitized(choices) }
    }

    /// The loop model `id` would load with now (nil: off, or its bundle is missing).
    public func depthLoop(for id: String) -> DepthLoop.Choice? {
        let chosen = state.withLock { $0.depthLoops[id] }
        return DepthLoop.resolve(model: root.appendingPathComponent(id, isDirectory: true), chosen: chosen)
    }

    /// D-081: the most context each model's tasks may use, by model id; a model not listed uses
    /// its own window. A limit can only lower the window (a GGUF server's slot is fixed when it
    /// starts, so nothing restarts).
    public func setContextLimits(_ limits: [String: Int]) {
        let models = state.withLock { state in
            state.contextLimits = limits.filter { $0.value > 0 }
            return state.models
        }
        // D-084: each model's prompt cache follows its limit.
        for (id, model) in models { model.setPromptCacheBytes(promptCacheBudget(for: id)) }
    }

    /// The context a model's tasks may use: its own window, lowered by the user's limit (D-081).
    /// The one place that decides it: `contextWindow(for:)` and the prompt cache both use it.
    func modelContextLimit(_ id: String) -> Int? {
        let native = Self.nativeContextWindow(root.appendingPathComponent(id, isDirectory: true))
        return ContextBudget.modelLimit(native: native, chosen: state.withLock({ $0.contextLimits[id] }))
    }

    /// D-084: the prompt cache model `id` keeps: the Settings value, raised to hold a whole
    /// conversation at its context limit (`KVCacheEstimate`). GGUF models keep their own.
    public func promptCacheBudget(for id: String) -> Int {
        let setting = state.withLock { $0.promptCacheBytes }
        let folder = root.appendingPathComponent(id, isDirectory: true)
        guard LlamaServerPlan.files(in: folder) == nil,
            let data = try? Data(contentsOf: folder.appendingPathComponent("config.json"))
        else { return setting }
        return KVCacheEstimate.budget(
            setting: setting,
            bytesPerToken: KVCacheEstimate.bytesPerToken(config: data),
            contextTokens: modelContextLimit(id)
        )
    }

    /// 2 GB per model: about a dozen agent prefixes and running conversations on a 4–9B model.
    public static let defaultPromptCacheBytes = 2 << 30

    public init(
        root: URL,
        defaultID: String?,
        idleUnload: Duration? = .seconds(3600),
        parallel: Int = 4,
        budget: Int64? = nil
    ) {
        self.root = root
        // MINIONS_GPU_BUDGET_GB (development only) pretends the GPU has less memory, to try eviction.
        let override = ProcessInfo.processInfo.environment["MINIONS_GPU_BUDGET_GB"].flatMap(Double.init)
            .map { Int64($0 * 1e9) }
        self.budget = budget ?? override ?? Int64(GPU.deviceInfo().maxRecommendedWorkingSetSize)
        state = Mutex(State(defaultID: defaultID, idleUnload: idleUnload, parallel: max(1, parallel)))
        // D-039: servers a crashed run left behind would hold GPU memory.
        LlamaServerLeftovers.stopOrphans()
    }

    /// Stops every GGUF model's server (at quit). MLX models go with the process.
    public func stopServers() async {
        let models = state.withLock { state in
            state.models.values.compactMap { $0 as? LlamaServerModel }
        }
        for model in models { await model.unload() }
        _ = state.withLock { state in
            state.loaded = state.loaded.filter { !(state.models[$0] is LlamaServerModel) }
        }
    }

    // MARK: Settings

    public var defaultID: String? { state.withLock { $0.defaultID } }

    /// The model tasks use when their agent names none. Takes effect for tasks not yet started.
    public func setDefault(_ id: String?) { state.withLock { $0.defaultID = id } }

    /// Generations at once on one model (D-037). Applies to every model, loaded or not.
    public func setParallel(_ n: Int) {
        let models = state.withLock { state in
            state.parallel = max(1, n)
            return Array(state.models.values)
        }
        for model in models { model.setParallel(max(1, n)) }
    }

    public var parallel: Int { state.withLock { $0.parallel } }

    /// D-068: memory per model for prompt caches kept between turns (0: keep none). Applies to
    /// every model now; counted when deciding whether a model fits (`makeRoom`).
    public func setPromptCacheBytes(_ bytes: Int) {
        let models = state.withLock { state in
            state.promptCacheBytes = max(0, bytes)
            return state.models
        }
        for (id, model) in models { model.setPromptCacheBytes(promptCacheBudget(for: id)) }
    }

    public var promptCacheBytes: Int { state.withLock { $0.promptCacheBytes } }

    /// Unload a model unused for this long; nil keeps it until the memory is needed.
    public func setIdleUnload(_ after: Duration?) { state.withLock { $0.idleUnload = after } }

    // MARK: ModelCatalog

    public func installed() async -> [ModelEntry] {
        let loaded = state.withLock { $0.loaded }
        return Self.folders(in: root).map {
            ModelEntry(
                id: $0.lastPathComponent,
                sizeBytes: Self.weightBytes($0),
                isLoaded: loaded.contains($0.lastPathComponent),
                contextWindow: Self.nativeContextWindow($0),
                external: ExternalEngineSpec.read(folder: $0).map {
                    "\($0.flavour == .anthropic ? "Claude" : "OpenAI") style at \($0.endpoint.host() ?? "")\($0.endpoint.port.map { ":\($0)" } ?? "")"
                }
            )
        }
    }

    public func defaultModelID() async -> String? { effectiveDefaultID }

    /// None chosen yet: the pinned default model if it is installed, else the first folder.
    public var effectiveDefaultID: String? {
        if let id = defaultID { return id }
        return DefaultModel.effectiveID(
            chosen: nil,
            installed: Self.folders(in: root).map(\.lastPathComponent)
        )
    }

    /// Model folders: not hidden, with a config.json (MLX) or one GGUF model (D-039); the pinned
    /// default model's folder only once the store has it complete (a damaged or other revision
    /// stays out until repaired).
    static func folders(in root: URL) -> [URL] {
        let fm = FileManager.default
        guard
            let entries = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
        else { return [] }
        let manifest = DefaultModel.manifest
        let defaultStatus = try? ModelStore(root: root).status(manifest)
        return entries.filter { folder in
            guard
                fm.fileExists(atPath: folder.appendingPathComponent("config.json").path)
                    || LlamaServerPlan.files(in: folder) != nil
                    || ExternalEngineSpec.read(folder: folder) != nil
            else {
                return false
            }
            if folder.lastPathComponent == manifest.id {
                return defaultStatus == .installed || defaultStatus == .unrecorded
            }
            return (try? ModelID.validate(folder.lastPathComponent)) != nil
        }
        .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Bytes of the weight files (`*.safetensors`, or `*.gguf`), about what the model takes once
    /// loaded.
    static func weightBytes(_ folder: URL) -> Int64 {
        if ExternalEngineSpec.read(folder: folder) != nil { return 0 }  // D-101: runs elsewhere
        if LlamaServerPlan.files(in: folder) != nil { return LlamaServerPlan.weightBytes(folder) }
        guard
            let walker = FileManager.default.enumerator(
                at: folder,
                includingPropertiesForKeys: [.fileSizeKey],
                options: [.skipsHiddenFiles]
            )
        else { return 0 }
        var total: Int64 = 0
        for case let file as URL in walker where file.pathExtension == "safetensors" {
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    // MARK: ChatModel

    /// BUG-02/BUG-04: the default tasks really get, chosen or not ("no model" only when none is installed).
    public var modelName: String { effectiveDefaultID ?? "no model" }

    public func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let id = try await self.resolve(request.modelID)
                    let model = try self.model(id)
                    self.touch(id)
                    for try await event in model.generate(request) { continuation.yield(event) }
                    self.touch(id)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// RT-008, D-081, D-083: the user's limit for the model (up to its own window), else 32K. Read from the
    /// folder each time, so nothing has to be loaded.
    public func contextWindow(for modelID: String?) async -> Int? {
        guard let id = try? await resolve(modelID) else { return nil }
        return modelContextLimit(id)
    }

    /// The model's own window: a GGUF's trained context from its header (D-098; nil when it
    /// can't be read, so the default limit applies), else `config.json`'s.
    static func nativeContextWindow(_ folder: URL) -> Int? {
        if let spec = ExternalEngineSpec.read(folder: folder) { return spec.contextWindow }
        if let files = LlamaServerPlan.files(in: folder) {
            return GGUFMetadata.contextLength(file: files.model)
        }
        let config = folder.appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: config) else { return nil }
        return ModelContextWindow.from(config: data)
    }

    /// Loads a model now (CLI `task run`, warm-up): with the same admission as a generation.
    public func load(_ id: String? = nil) async throws {
        let resolved = try await resolve(id)
        try await model(resolved).load()
        touch(resolved)
    }

    private func resolve(_ id: String?) async throws -> String {
        let wanted: String? = if let id { id } else { await defaultModelID() }
        guard let wanted else {
            throw MinionsError.modelUnavailable("No model is installed. Download one in Setup.")
        }
        guard Self.folders(in: root).contains(where: { $0.lastPathComponent == wanted }) else {
            throw MinionsError.modelUnavailable("\(wanted) isn't in the models folder.")
        }
        return wanted
    }

    /// The model object for `id`, made on first use; its weights load on its first generation.
    private func model(_ id: String) throws -> any LibraryModel {
        try ModelID.validate(id)
        let cacheBytes = promptCacheBudget(for: id)
        return state.withLock { state in
            if let existing = state.models[id] { return existing }
            let folder = root.appendingPathComponent(id, isDirectory: true)
            // D-101: a server elsewhere; nothing to load or make room for.
            if let spec = ExternalEngineSpec.read(folder: folder) {
                let made = ExternalEngineModel(id: id, spec: spec, key: engineKeys)
                state.models[id] = made
                return made
            }
            if let files = LlamaServerPlan.files(in: folder) {
                // D-098: each slot holds the model's context limit (Settings ▸ Models), read when
                // the server starts.
                let made = LlamaServerModel(
                    id: id,
                    files: files,
                    parallel: state.parallel,
                    contextPerSlot: { [weak self] in
                        self?.modelContextLimit(id) ?? LlamaServerPlan.defaultContextPerSlot
                    }
                ) { [weak self] in
                    try await self?.makeRoom(for: id, folder: folder)
                }
                state.models[id] = made
                return made
            }
            let made = MLXChatModel(
                directory: folder,
                gate: SingleFlight(limit: state.parallel),
                promptCacheBytes: cacheBytes,
                depthLoop: { [weak self] in self?.depthLoop(for: id) }
            ) {
                [weak self] in
                try await self?.makeRoom(for: id, folder: folder)
            }
            state.models[id] = made
            return made
        }
    }

    private func touch(_ id: String) { state.withLock { $0.lastUsed[id] = Date() } }

    // MARK: Memory

    /// Just before `id` loads, one load at a time: unloads idle models that must go, waits while
    /// the room is held by models still generating, or refuses one too big for this Mac.
    private func makeRoom(for id: String, folder: URL) async throws {
        try await loadGate.acquire()
        defer { loadGate.release() }
        // Weights plus the prompt caches it may keep (D-068, D-084).
        let bytes = Self.weightBytes(folder) + Int64(promptCacheBudget(for: id))
        var announced = false
        while true {
            let (resident, models) = residents(excluding: id)
            switch ModelAdmission.plan(bytes: bytes, budget: budget, resident: resident) {
            case .fits:
                break
            case .evict(let ids):
                for other in ids {
                    log.info("unloading \(other, privacy: .public) to make room for \(id, privacy: .public)")
                    await models[other]?.unload()
                    _ = state.withLock { $0.loaded.remove(other) }
                }
            case .wait:
                if !announced {
                    log.info("\(id, privacy: .public) waits for memory held by models still generating")
                    announced = true
                }
                try await Task.sleep(for: .milliseconds(500))
                continue
            case .tooLarge(let need, let budget):
                throw MinionsError.modelUnavailable(
                    "\(id) needs about \(Self.gb(need)) of GPU memory and this Mac allows \(Self.gb(budget))."
                )
            }
            break
        }
        _ = state.withLock { $0.loaded.insert(id) }
        log.info(
            "loading \(id, privacy: .public) (\(Self.gb(bytes), privacy: .public) of weights, budget \(Self.gb(self.budget), privacy: .public))"
        )
    }

    /// The loaded models other than `id`, with whether each is generating now.
    private func residents(excluding id: String?) -> ([ModelAdmission.Resident], [String: any LibraryModel]) {
        let loaded = state.withLock { $0.loaded.filter { $0 != id } }
        let caches = Dictionary(uniqueKeysWithValues: loaded.map { ($0, promptCacheBudget(for: $0)) })
        return state.withLock { state in
            (
                state.loaded.filter { $0 != id }.map {
                    ModelAdmission.Resident(
                        id: $0,
                        bytes: Self.weightBytes(self.root.appendingPathComponent($0))
                            + Int64(caches[$0] ?? state.promptCacheBytes),
                        lastUsed: state.lastUsed[$0] ?? .distantPast,
                        busy: (state.models[$0]?.generating ?? 0) > 0
                    )
                },
                state.models
            )
        }
    }

    /// Unloads models idle past the limit. Call periodically (the app does, once a minute); a
    /// model generating now is never idle.
    public func unloadIdle(now: Date = Date()) async {
        guard loadGate.tryAcquire() else { return }
        defer { loadGate.release() }
        let after = state.withLock { $0.idleUnload }
        let (resident, models) = residents(excluding: nil)
        for id in ModelAdmission.idle(resident, now: now, after: after) {
            log.info("unloading \(id, privacy: .public): idle")
            await models[id]?.unload()
            _ = state.withLock { $0.loaded.remove(id) }
        }
    }

    static func gb(_ bytes: Int64) -> String { String(format: "%.1f GB", Double(bytes) / 1e9) }
}
