// swift-format-ignore-file
// Vendored from mlx-swift-lm (its own style, e.g. B/S shape names), kept close to upstream so it can be diffed against new releases.
// Copyright © 2026 Apple Inc. (MIT). Copied from mlx-swift-lm a390d50
// (Libraries/MLXLLM/Models/Qwen4Exp.swift), D-133; MLX-Minions adds image input: MRoPE
// positions, the vision tower and the image prefill, after mlx-lm PR #2141 (9e1accb7,
// `qwen4_exp/{layers,model,vision}.py`). Types renamed Qwen4Exp → Qwen4VL.
//
// Qwen4 MoE / Qwen3.8-Flash-Next: qwen3_next with QSA sparse attention, hyper-connections
// and an n-gram embedding (PLE).

import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXNN
import MLXVLM

// MARK: - Configuration

public struct Qwen4VLConfiguration: Decodable, Sendable {
    var modelType: String
    var text: Qwen4VLTextConfiguration
    var vision: Qwen4VLVisionConfiguration?
    var imageTokenId: Int

    enum CodingKeys: String, CodingKey {
        case modelType = "model_type"
        case text = "text_config"
        case vision = "vision_config"
        case imageTokenId = "image_token_id"
    }

    /// `text_config.rope_parameters.mrope_section`.
    private struct RopeSections: Decodable {
        struct Parameters: Decodable {
            let mropeSection: [Int]?
            enum CodingKeys: String, CodingKey { case mropeSection = "mrope_section" }
        }
        let ropeParameters: Parameters?
        enum CodingKeys: String, CodingKey { case ropeParameters = "rope_parameters" }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.modelType =
            try container.decodeIfPresent(String.self, forKey: .modelType) ?? "qwen4_exp"
        self.text = try container.decode(Qwen4VLTextConfiguration.self, forKey: .text)
        self.vision = try container.decodeIfPresent(
            Qwen4VLVisionConfiguration.self,
            forKey: .vision
        )
        self.imageTokenId =
            try container.decodeIfPresent(Int.self, forKey: .imageTokenId) ?? 248_056
        let sections = try? container.decode(RopeSections.self, forKey: .text)
        if let mrope = sections?.ropeParameters?.mropeSection, mrope.count == 3 {
            text.mropeSection = mrope
        }
    }
}

struct Qwen4VLVisionConfiguration: Decodable, Sendable {
    var depth: Int
    var hiddenSize: Int
    var intermediateSize: Int
    var numHeads: Int
    var outHiddenSize: Int
    var numPositionEmbeddings: Int
    var inChannels: Int
    var patchSize: Int
    var spatialMergeSize: Int
    var temporalPatchSize: Int

    enum CodingKeys: String, CodingKey {
        case depth
        case hiddenSize = "hidden_size"
        case intermediateSize = "intermediate_size"
        case numHeads = "num_heads"
        case outHiddenSize = "out_hidden_size"
        case numPositionEmbeddings = "num_position_embeddings"
        case inChannels = "in_channels"
        case patchSize = "patch_size"
        case spatialMergeSize = "spatial_merge_size"
        case temporalPatchSize = "temporal_patch_size"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        depth = try c.decode(Int.self, forKey: .depth)
        hiddenSize = try c.decode(Int.self, forKey: .hiddenSize)
        intermediateSize = try c.decode(Int.self, forKey: .intermediateSize)
        numHeads = try c.decode(Int.self, forKey: .numHeads)
        outHiddenSize = try c.decode(Int.self, forKey: .outHiddenSize)
        numPositionEmbeddings = try c.decode(Int.self, forKey: .numPositionEmbeddings)
        inChannels = try c.decodeIfPresent(Int.self, forKey: .inChannels) ?? 3
        patchSize = try c.decodeIfPresent(Int.self, forKey: .patchSize) ?? 16
        spatialMergeSize = try c.decodeIfPresent(Int.self, forKey: .spatialMergeSize) ?? 2
        temporalPatchSize = try c.decodeIfPresent(Int.self, forKey: .temporalPatchSize) ?? 2
    }
}

struct Qwen4VLTextConfiguration: Codable, Sendable {
    var hiddenSize: Int
    var hiddenLayers: Int
    var attentionHeads: Int
    var kvHeads: Int
    var headDim: Int
    var vocabularySize: Int
    var rmsNormEps: Float
    var ropeParameters: [String: StringOrNumber]
    var eosTokenIds: StringOrNumber
    var numExperts: Int
    var numExpertsPerTok: Int
    var moeIntermediateSize: Int
    var sharedExpertIntermediateSize: Int
    var linearNumKeyHeads: Int
    var linearNumValueHeads: Int
    var linearKeyHeadDim: Int
    var linearValueHeadDim: Int
    var linearConvKernelDim: Int
    var hcCount: Int
    var hcLowrank: Int
    var indexerHeads: Int
    var indexerKVHeads: Int
    var indexerHeadDim: Int
    var indexerBudget: Int
    var indexerCompressRatio: Int
    var ngramSize: Int
    var headsPerNgram: Int
    var ngramVocabSizeBase: Int
    var pleEmbedDim: Int
    var pleLayerIds: [Int]
    // config.json has no `seed`, which the n-gram hash uses.
    var pleConvKernelSize: Int
    var seed: Int
    var layerTypes: [String]
    var fullAttentionInterval: Int
    var outputGateType: String
    var hiddenAct: String
    var tieWordEmbeddings: Bool

    // Derived from `rope_parameters` and `eos_token_id`.
    var ropeTheta: Float = 0
    // Set from `rope_parameters.mrope_section` by `Qwen4VLConfiguration`.
    var mropeSection: [Int] = [11, 11, 10]
    var partialRotaryFactor: Float = 1
    var eosTokenId: Int = 0

    enum CodingKeys: String, CodingKey {
        case hiddenSize = "hidden_size"
        case hiddenLayers = "num_hidden_layers"
        case attentionHeads = "num_attention_heads"
        case kvHeads = "num_key_value_heads"
        case headDim = "head_dim"
        case vocabularySize = "vocab_size"
        case rmsNormEps = "rms_norm_eps"
        case ropeParameters = "rope_parameters"
        case eosTokenIds = "eos_token_id"
        case numExperts = "num_experts"
        case numExpertsPerTok = "num_experts_per_tok"
        case moeIntermediateSize = "moe_intermediate_size"
        case sharedExpertIntermediateSize = "shared_expert_intermediate_size"
        case linearNumKeyHeads = "linear_num_key_heads"
        case linearNumValueHeads = "linear_num_value_heads"
        case linearKeyHeadDim = "linear_key_head_dim"
        case linearValueHeadDim = "linear_value_head_dim"
        case linearConvKernelDim = "linear_conv_kernel_dim"
        case hcCount = "hc_count"
        case hcLowrank = "hc_lowrank"
        case indexerHeads = "indexer_n_heads"
        case indexerKVHeads = "indexer_kv_heads"
        case indexerHeadDim = "indexer_head_dim"
        case indexerBudget = "indexer_budget"
        case indexerCompressRatio = "indexer_compress_ratio"
        case ngramSize = "ngram_size"
        case headsPerNgram = "heads_per_ngram"
        case ngramVocabSizeBase = "ngram_vocab_size_base"
        case pleEmbedDim = "ple_embed_dim"
        case pleLayerIds = "ple_layer_ids"
        case pleConvKernelSize = "ple_conv_kernel_size"
        case seed
        case layerTypes = "layer_types"
        case fullAttentionInterval = "full_attention_interval"
        case outputGateType = "output_gate_type"
        case hiddenAct = "hidden_act"
        case tieWordEmbeddings = "tie_word_embeddings"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hiddenSize = try c.decode(Int.self, forKey: .hiddenSize)
        hiddenLayers = try c.decode(Int.self, forKey: .hiddenLayers)
        attentionHeads = try c.decode(Int.self, forKey: .attentionHeads)
        kvHeads = try c.decode(Int.self, forKey: .kvHeads)
        headDim = try c.decode(Int.self, forKey: .headDim)
        vocabularySize = try c.decode(Int.self, forKey: .vocabularySize)
        rmsNormEps = try c.decode(Float.self, forKey: .rmsNormEps)
        ropeParameters = try c.decode([String: StringOrNumber].self, forKey: .ropeParameters)
        eosTokenIds = try c.decode(StringOrNumber.self, forKey: .eosTokenIds)
        numExperts = try c.decode(Int.self, forKey: .numExperts)
        numExpertsPerTok = try c.decode(Int.self, forKey: .numExpertsPerTok)
        moeIntermediateSize = try c.decode(Int.self, forKey: .moeIntermediateSize)
        sharedExpertIntermediateSize = try c.decode(
            Int.self,
            forKey: .sharedExpertIntermediateSize
        )
        linearNumKeyHeads = try c.decode(Int.self, forKey: .linearNumKeyHeads)
        linearNumValueHeads = try c.decode(Int.self, forKey: .linearNumValueHeads)
        linearKeyHeadDim = try c.decode(Int.self, forKey: .linearKeyHeadDim)
        linearValueHeadDim = try c.decode(Int.self, forKey: .linearValueHeadDim)
        linearConvKernelDim = try c.decode(Int.self, forKey: .linearConvKernelDim)
        hcCount = try c.decode(Int.self, forKey: .hcCount)
        hcLowrank = try c.decode(Int.self, forKey: .hcLowrank)
        indexerHeads = try c.decode(Int.self, forKey: .indexerHeads)
        indexerKVHeads = try c.decode(Int.self, forKey: .indexerKVHeads)
        indexerHeadDim = try c.decode(Int.self, forKey: .indexerHeadDim)
        indexerBudget = try c.decode(Int.self, forKey: .indexerBudget)
        indexerCompressRatio = try c.decode(Int.self, forKey: .indexerCompressRatio)
        ngramSize = try c.decode(Int.self, forKey: .ngramSize)
        headsPerNgram = try c.decode(Int.self, forKey: .headsPerNgram)
        ngramVocabSizeBase = try c.decode(Int.self, forKey: .ngramVocabSizeBase)
        pleEmbedDim = try c.decode(Int.self, forKey: .pleEmbedDim)
        pleLayerIds = try c.decode([Int].self, forKey: .pleLayerIds)
        pleConvKernelSize = try c.decodeIfPresent(Int.self, forKey: .pleConvKernelSize) ?? 4
        seed = try c.decodeIfPresent(Int.self, forKey: .seed) ?? 1234
        fullAttentionInterval =
            try c.decodeIfPresent(Int.self, forKey: .fullAttentionInterval) ?? 4
        hiddenAct = try c.decodeIfPresent(String.self, forKey: .hiddenAct) ?? "silu"
        outputGateType = try c.decodeIfPresent(String.self, forKey: .outputGateType) ?? hiddenAct
        tieWordEmbeddings = try c.decodeIfPresent(Bool.self, forKey: .tieWordEmbeddings) ?? false

        layerTypes = try c.decodeIfPresent([String].self, forKey: .layerTypes) ?? []
        if layerTypes.isEmpty {
            let interval = fullAttentionInterval
            layerTypes = (0..<hiddenLayers).map {
                ($0 + 1) % interval == 0 ? "full_attention" : "linear_attention"
            }
        }

        guard let theta = ropeParameters["rope_theta"]?.asFloat() else {
            throw DecodingError.dataCorruptedError(
                forKey: .ropeParameters,
                in: c,
                debugDescription: "rope_parameters needs a numeric rope_theta"
            )
        }
        ropeTheta = theta
        partialRotaryFactor = ropeParameters["partial_rotary_factor"]?.asFloat() ?? 1

        switch eosTokenIds {
        case .int(let id):
            eosTokenId = id
        case .ints(let ids) where !ids.isEmpty:
            eosTokenId = ids[0]
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .eosTokenIds,
                in: c,
                debugDescription: "eos_token_id must be an integer or a nonempty integer list"
            )
        }
    }
}

extension Qwen4VLConfiguration: ModelConfigurationValidating {
    public func validateModelConfiguration() throws {
        let args = text
        func invalid(_ message: String) -> ModelFactoryError {
            .invalidConfiguration("qwen4_exp: \(message)")
        }
        guard args.layerTypes.count == args.hiddenLayers else {
            throw invalid(
                "layer_types has \(args.layerTypes.count) entries for \(args.hiddenLayers) layers"
            )
        }
        let kinds = Set(args.layerTypes)
        guard kinds == ["linear_attention", "full_attention"] else {
            throw invalid(
                "layer_types must mix linear_attention and full_attention layers, got \(kinds.sorted())"
            )
        }
        // The PLE state lives in the linear-attention layer cache.
        for id in args.pleLayerIds {
            guard (1...args.hiddenLayers).contains(id),
                args.layerTypes[id - 1] == "linear_attention"
            else {
                throw invalid("ple_layer_ids entry \(id) is not a linear_attention layer (1-based)")
            }
        }
        guard args.indexerKVHeads == 1 else {
            throw invalid("indexer_kv_heads must be 1, got \(args.indexerKVHeads)")
        }
        guard args.indexerCompressRatio > 0, args.indexerBudget >= args.indexerCompressRatio else {
            throw invalid("indexer_budget must hold at least one indexer_compress_ratio block")
        }
        guard args.ngramSize >= 2, args.headsPerNgram > 0 else {
            throw invalid("ngram_size must be at least 2 and heads_per_ngram positive")
        }
        let ngramHeads = (args.ngramSize - 1) * args.headsPerNgram
        guard args.pleEmbedDim % ngramHeads == 0 else {
            throw invalid("ple_embed_dim must divide into \(ngramHeads) n-gram heads")
        }
    }
}

// MARK: - Norms

/// RMSNorm, optionally per `groupSize` slice; `weight` holds the folded `1 + w`.
private final class Qwen4VLRMSNorm: Module, UnaryLayer {
    let weight: MLXArray
    let eps: Float
    let groupSize: Int?

    init(dimensions: Int, groupSize: Int? = nil, eps: Float) {
        self.weight = MLXArray.ones([dimensions])
        self.eps = eps
        self.groupSize = groupSize
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        guard let groupSize else {
            return MLXFast.rmsNorm(x, weight: weight, eps: eps)
        }
        let shape = x.shape
        let grouped = x.reshaped(Array(shape.dropLast()) + [-1, groupSize])
        return MLXFast.rmsNorm(grouped, weight: .mlxNone, eps: eps).reshaped(shape) * weight
    }
}

/// Gated RMSNorm; the checkpoint stores `weight` as is.
private final class Qwen4VLRMSNormGated: Module {
    let weight: MLXArray
    let eps: Float
    let sigmoidGate: Bool

    init(dimensions: Int, activation: String, eps: Float) {
        self.weight = MLXArray.ones([dimensions])
        self.eps = eps
        self.sigmoidGate = activation == "sigmoid"
        super.init()
    }

    func callAsFunction(_ x: MLXArray, gate: MLXArray) -> MLXArray {
        let out = MLXFast.rmsNorm(x, weight: weight, eps: eps)
        let gate = gate.asType(.float32)
        return (out * (sigmoidGate ? sigmoid(gate) : silu(gate))).asType(x.dtype)
    }
}

// MARK: - QSA sparse attention

/// The raw indexer keys of one attention layer, and the pooled keys of their complete blocks.
///
/// Cache policy skips it: KV quantization and capacity would break the block indices,
/// and the Python model never quantizes these layers' caches. The pooled blocks are not
/// saved: they are rebuilt from the raw keys.
// MARK: - Positions (MLX-Minions)

/// RoPE at (t, h, w) positions with the axes interleaved (MRoPE), as mlx-lm's `MRoPE`: with
/// all three equal it is the plain RoPE (non-traditional, same frequencies).
private final class Qwen4VLMRoPE {
    let dims: Int
    let axis: MLXArray
    let invFreq: MLXArray

    init(dimensions: Int, base: Float, sections: [Int]) {
        dims = dimensions
        var axis = [Int32](repeating: 0, count: dimensions / 2)
        for a in 1...2 {
            var i = a
            while i < Swift.min(3 * sections[a], dimensions / 2) {
                axis[i] = Int32(a)
                i += 3
            }
        }
        self.axis = MLXArray(axis)
        invFreq = MLXArray(
            stride(from: 0, to: dimensions, by: 2).map {
                Float(1 / pow(Double(base), Double($0) / Double(dimensions)))
            }
        )
    }

    /// `x` [B, H, S, D] at `positions` [B, S, 3].
    func callAsFunction(_ x: MLXArray, positions: MLXArray) -> MLXArray {
        let angles = take(positions, axis, axis: -1).asType(.float32) * invFreq
        let cos = expandedDimensions(MLX.cos(angles), axis: 1).asType(x.dtype)
        let sin = expandedDimensions(MLX.sin(angles), axis: 1).asType(x.dtype)
        let half = dims / 2
        let x1 = x[.ellipsis, ..<half]
        let x2 = x[.ellipsis, half..<dims]
        return concatenated([x1 * cos - x2 * sin, x2 * cos + x1 * sin, x[.ellipsis, dims...]], axis: -1)
    }
}

/// The positions of one forward's tokens. Plain text keeps all three axes equal and takes the
/// fused 1-D RoPE; a chunk with image tokens carries its (t, h, w) grid.
struct Qwen4VLPositions {
    /// The position of the chunk's first token, for plain text.
    let textStart: Int
    /// [B, S, 3] positions when the chunk holds image tokens.
    let grid: MLXArray?
    /// The position of the text that follows the chunk.
    let next: Int
    /// TRIAL (D-038): batched text, each row's start position (rows differ in length).
    var rowStarts: [Int]? = nil

    /// [B, S, 3] positions, for the indexer cache.
    func all(batch: Int, length: Int) -> MLXArray {
        if let grid { return grid }
        let row = MLXArray(Int32(textStart)..<Int32(textStart + length))
        return broadcast(row.reshaped(1, length, 1), to: [batch, length, 3])
    }

    fileprivate func apply(_ x: MLXArray, rope: RoPE, mrope: Qwen4VLMRoPE) -> MLXArray {
        if let grid { return mrope(x, positions: grid) }
        if let rowStarts, let first = rowStarts.first, rowStarts.contains(where: { $0 != first }) {
            return rope(x, offset: MLXArray(rowStarts.map { Int32($0) }))
        }
        return rope(x, offset: rowStarts?.first ?? textStart)
    }

    /// Row `b` of a batched text chunk of `length` tokens, as a single-row chunk.
    func row(_ b: Int, length: Int) -> Qwen4VLPositions {
        let start = rowStarts?[b] ?? textStart
        return Qwen4VLPositions(textStart: start, grid: nil, next: start + length)
    }
}

private final class Qwen4VLIndexerKeyCache: BaseKVCache, AuxiliaryKVCache, BatchableKVCache {
    // TRIAL (D-038): a single row joins a batch through `merge`; the row operations belong to
    // the batch (`Qwen4VLBatchIndexerKeyCache`).
    func filter(batchIndices: MLXArray) {
        preconditionFailure("Qwen4VLIndexerKeyCache is one row; merge rows into a batch first")
    }
    func extend(other: any KVCache) {
        preconditionFailure("Qwen4VLIndexerKeyCache is one row; merge rows into a batch first")
    }
    func validateExtension(other: any KVCache) throws {
        throw Qwen4VLBatchError( "Qwen4VLIndexerKeyCache is one row; merge rows first")
    }
    func extract(_ index: Int) -> any KVCache {
        precondition(index == 0, "Qwen4VLIndexerKeyCache holds one row")
        return copy()
    }
    static func merge(_ caches: [any KVCache]) throws -> any BatchableKVCache {
        try Qwen4VLBatchIndexerKeyCache.merge(caches)
    }

    override class var serializedClassName: String? { "MinionsMLX.Qwen4VLIndexerKeyCache" }

    private static let registration: Void = {
        try! registerKVCacheType(Qwen4VLIndexerKeyCache.self)
    }()

    static func register() {
        _ = registration
    }

    override class func restore(state: [MLXArray], metaState: [String]) throws -> any KVCache {
        guard metaState == [""], state.count <= 2 else {
            throw CorruptState()
        }
        let cache = Qwen4VLIndexerKeyCache()
        if !state.isEmpty {
            cache.state = state
        }
        return cache
    }

    private struct CorruptState: LocalizedError {
        var errorDescription: String? {
            "Corrupt prompt cache: Qwen4VLIndexerKeyCache holds at most two arrays."
        }
    }

    private var keys: MLXArray?
    // MLX-Minions: each token's (t, h, w) position [B, L, 3], and the next text position.
    private var positions: MLXArray?
    private(set) var nextPosition = 0
    private var pooled: MLXArray?
    private var pooledCount = 0
    private var pooledRatio = 1
    private let step = 256

    override init() {
        Self.register()
        super.init()
    }

    /// `buffer` with room for `new` after its first `used` rows.
    private func reserve(_ buffer: MLXArray?, used: Int, for new: MLXArray) -> MLXArray {
        if let buffer, used + new.dim(1) <= buffer.dim(1) {
            return buffer
        }
        let steps = (step + new.dim(1) - 1) / step
        let grown = MLXArray.zeros([new.dim(0), steps * step, new.dim(2)], dtype: new.dtype)
        guard var current = buffer else {
            return grown
        }
        if used % step != 0 {
            current = current[0..., ..<used, 0...]
        }
        return concatenated([current, grown], axis: 1)
    }

    /// Append `newKeys` `[B, S, D]` at `newPositions` `[B, S, 3]` and return every key so far.
    func append(_ newKeys: MLXArray, positions newPositions: MLXArray, next: Int) -> MLXArray {
        let previous = offset
        keys = reserve(keys, used: previous, for: newKeys)
        let typed = newPositions.asType(.int32)
        positions = reserve(positions, used: previous, for: typed)
        offset += newKeys.dim(1)
        keys![0..., previous..<offset, 0...] = newKeys
        positions![0..., previous..<offset, 0...] = typed
        nextPosition = next
        return keys![0..., ..<offset, 0...]
    }

    /// One past the largest position of the last token: where text continues.
    private func recomputeNextPosition() {
        guard offset > 0, let positions else {
            nextPosition = offset
            return
        }
        nextPosition = positions[0..., offset - 1, 0...].max().item(Int.self) + 1
    }

    /// The pooled keys `[B, offset / ratio, D]` of every complete block.
    ///
    /// `pool(keys, starts)` pools the raw keys of the blocks from `first` on, `starts` being
    /// the positions of their first tokens. It runs only on blocks completed since the last call.
    func pooledBlocks(ratio: Int, pool: (MLXArray, MLXArray) -> MLXArray) -> MLXArray {
        if ratio != pooledRatio {
            pooledRatio = ratio
            pooledCount = 0
        }
        let blockCount = offset / ratio
        if blockCount > pooledCount, let keys {
            let first = pooledCount
            let starts = positions![
                0...,
                .stride(from: first * ratio, to: blockCount * ratio, by: ratio),
                0...
            ]
            let new = pool(keys[0..., (first * ratio)..<(blockCount * ratio), 0...], starts)
            pooled = reserve(pooled, used: first, for: new)
            pooled![0..., first..<blockCount, 0...] = new
            pooledCount = blockCount
        }
        guard let pooled else {
            preconditionFailure("Qwen4VLIndexerKeyCache has no complete block")
        }
        return pooled[0..., ..<blockCount, 0...]
    }

    override func innerState() -> [MLXArray] {
        [keys, positions, pooled].compactMap { $0 }
    }

    override var state: [MLXArray] {
        get {
            guard let keys, let positions else { return [] }
            return [keys[0..., ..<offset, 0...], positions[0..., ..<offset, 0...]]
        }
        set {
            precondition(newValue.count <= 2, "Qwen4VLIndexerKeyCache state holds two arrays")
            keys = newValue.first
            offset = keys?.dim(1) ?? 0
            if newValue.count == 2 {
                positions = newValue[1]
            } else if let keys {
                let row = MLXArray(Int32(0)..<Int32(offset))
                positions = broadcast(row.reshaped(1, offset, 1), to: [keys.dim(0), offset, 3])
            } else {
                positions = nil
            }
            recomputeNextPosition()
            pooled = nil
            pooledCount = 0
        }
    }

    override var isTrimmable: Bool { true }

    // A block that loses a token is pooled again once it is complete.
    @discardableResult
    override func trim(_ n: Int) -> Int {
        let trimmed = Swift.min(Swift.max(n, 0), offset)
        offset -= trimmed
        pooledCount = Swift.min(pooledCount, offset / pooledRatio)
        recomputeNextPosition()
        return trimmed
    }

    override func copy() -> any KVCache {
        let new = Qwen4VLIndexerKeyCache()
        let s = state
        if !s.isEmpty {
            new.state = s.map { $0[.ellipsis] }
        }
        new.nextPosition = nextPosition
        if let pooled, pooledCount > 0 {
            new.pooled = pooled[0..., ..<pooledCount, 0...]
            new.pooledCount = pooledCount
            new.pooledRatio = pooledRatio
        }
        return new
    }

    override func update(keys: MLXArray, values: MLXArray) -> (MLXArray, MLXArray) {
        preconditionFailure("Qwen4VLIndexerKeyCache stores indexer keys; use append(_:)")
    }
}

/// TRIAL (D-038): why indexer rows cannot be batched.
private struct Qwen4VLBatchError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// TRIAL (D-038): the indexer keys of a batch, kept as one single-row cache per row. The
/// indexer pools blocks from each row's own first token, so rows are never padded here; the
/// indexer builds each row's mask on its own keys and left-pads it to the batch width.
private final class Qwen4VLBatchIndexerKeyCache: BaseKVCache, AuxiliaryKVCache, BatchableKVCache {
    private(set) var rows: [Qwen4VLIndexerKeyCache]

    init(rows: [Qwen4VLIndexerKeyCache]) {
        self.rows = rows
        super.init()
        sync()
    }

    /// `offset` is the longest row, as `BatchKVCache` counts it.
    func sync() {
        offset = rows.map(\.offset).max() ?? 0
    }

    func filter(batchIndices: MLXArray) {
        rows = batchIndices.asArray(Int32.self).map { rows[Int($0)] }
        sync()
    }

    func extend(other: any KVCache) {
        guard let other = other as? Qwen4VLBatchIndexerKeyCache else {
            preconditionFailure("Qwen4VLBatchIndexerKeyCache extends only with its own kind")
        }
        rows += other.rows
        sync()
    }

    func validateExtension(other: any KVCache) throws {
        guard other is Qwen4VLBatchIndexerKeyCache else {
            throw Qwen4VLBatchError( "Qwen4VLBatchIndexerKeyCache extends only with its own kind")
        }
    }

    func extract(_ index: Int) -> any KVCache {
        rows[index].copy()
    }

    static func merge(_ caches: [any KVCache]) throws -> any BatchableKVCache {
        var rows: [Qwen4VLIndexerKeyCache] = []
        for cache in caches {
            switch cache {
            case let row as Qwen4VLIndexerKeyCache:
                rows.append(row.copy() as! Qwen4VLIndexerKeyCache)
            case let batch as Qwen4VLBatchIndexerKeyCache:
                rows += batch.rows.map { $0.copy() as! Qwen4VLIndexerKeyCache }
            default:
                throw Qwen4VLBatchError( "\(type(of: cache)) is not a Qwen4 indexer key cache")
            }
        }
        return Qwen4VLBatchIndexerKeyCache(rows: rows)
    }

    override func innerState() -> [MLXArray] {
        rows.flatMap { $0.innerState() }
    }

    override var state: [MLXArray] {
        get { rows.flatMap { $0.innerState() } }
        set { preconditionFailure("Qwen4VLBatchIndexerKeyCache rows are saved one at a time (extract)") }
    }

    override func copy() -> any KVCache {
        Qwen4VLBatchIndexerKeyCache(rows: rows.map { $0.copy() as! Qwen4VLIndexerKeyCache })
    }

    override func update(keys: MLXArray, values: MLXArray) -> (MLXArray, MLXArray) {
        preconditionFailure("Qwen4VLBatchIndexerKeyCache stores indexer keys per row")
    }
}

/// Select, per query, a budget of compressed key blocks.
private final class Qwen4VLQSAIndexer: Module {
    let heads: Int
    let headDim: Int
    let tokenBudget: Int
    let compressRatio: Int
    let blockTopK: Int

    @ModuleInfo(key: "index_qk_proj") var indexQKProj: Linear
    @ModuleInfo(key: "q_layernorm") var qLayerNorm: Qwen4VLRMSNorm
    @ModuleInfo(key: "k_layernorm") var kLayerNorm: Qwen4VLRMSNorm
    let rope: RoPE
    // Pooled block keys take the position of the block's first token.
    let mrope: Qwen4VLMRoPE

    init(_ args: Qwen4VLTextConfiguration) {
        heads = args.indexerHeads
        headDim = args.indexerHeadDim
        tokenBudget = args.indexerBudget
        compressRatio = args.indexerCompressRatio
        blockTopK = tokenBudget / compressRatio
        _indexQKProj.wrappedValue = Linear(
            args.hiddenSize,
            (heads + args.indexerKVHeads) * headDim,
            bias: false
        )
        _qLayerNorm.wrappedValue = Qwen4VLRMSNorm(dimensions: headDim, eps: args.rmsNormEps)
        _kLayerNorm.wrappedValue = Qwen4VLRMSNorm(dimensions: headDim, eps: args.rmsNormEps)
        let rotaryDim = Int(Float(args.headDim) * args.partialRotaryFactor)
        rope = RoPE(dimensions: rotaryDim, base: args.ropeTheta)
        mrope = Qwen4VLMRoPE(
            dimensions: rotaryDim,
            base: args.ropeTheta,
            sections: args.mropeSection
        )
        super.init()
    }

    /// Pool raw keys `[B, n * ratio, D]` into `[B, n, D]` blocks at `starts` `[B, n, 3]`.
    private func pool(_ keys: MLXArray, starts: MLXArray) -> MLXArray {
        let blocks = keys.reshaped(keys.dim(0), -1, compressRatio, headDim)
        let pooled = blocks.asType(.float32).mean(axis: 2).asType(keys.dtype)
        return mrope(expandedDimensions(kLayerNorm(pooled), axis: 1), positions: starts)
            .squeezed(axis: 1)
    }

    /// TRIAL (D-038): the mask of a batch whose rows end together (left padding). Each row is
    /// indexed on its own unpadded keys; its mask (or, under the budget, its causal mask) is
    /// left-padded with `false` to the batch width. `nil` when every row is under the budget,
    /// where the batch's own padded causal mask is enough.
    func batched(
        _ x: MLXArray,
        cache: Qwen4VLBatchIndexerKeyCache,
        positions: Qwen4VLPositions
    ) -> MLXArray? {
        let S = x.dim(1)
        var masks: [MLXArray?] = []
        for (b, row) in cache.rows.enumerated() {
            masks.append(self(x[b ..< (b + 1)], cache: row, positions: positions.row(b, length: S)))
        }
        cache.sync()
        guard masks.contains(where: { $0 != nil }) else { return nil }
        let lengths = cache.rows.map(\.offset)
        let width = lengths.max() ?? 0
        var rows: [MLXArray] = []
        for (mask, length) in zip(masks, lengths) {
            let own: MLXArray
            if let mask {
                own = mask
            } else {
                let columns = MLXArray(Int32(0) ..< Int32(length))[.newAxis, 0...]
                let queries = MLXArray(Int32(length - S) ..< Int32(length))[0..., .newAxis]
                own = (columns .<= queries).reshaped(1, 1, S, length)
            }
            let pad = width - length
            rows.append(
                pad == 0
                    ? own
                    : concatenated([MLXArray.zeros([1, 1, S, pad], dtype: .bool), own], axis: -1)
            )
        }
        return concatenated(rows, axis: 0)
    }

    /// A boolean mask `[B, 1, S, keys]`, or `nil` when the causal mask is enough.
    func callAsFunction(
        _ x: MLXArray,
        cache: Qwen4VLIndexerKeyCache?,
        positions: Qwen4VLPositions
    ) -> MLXArray? {
        let B = x.dim(0)
        let S = x.dim(1)
        let r = compressRatio
        let qk = indexQKProj(x)
        let split = heads * headDim
        let q = qk[.ellipsis, ..<split].reshaped(B, S, heads, headDim)
        // One key head (`indexer_kv_heads` is 1).
        var rawK = qk[.ellipsis, split...].reshaped(B, S, headDim)

        let offset = cache?.offset ?? 0
        let tokenPositions = positions.all(batch: B, length: S)
        if let cache {
            rawK = cache.append(rawK, positions: tokenPositions, next: positions.next)
        }
        let kvLength = rawK.dim(1)

        // Every visible token fits in the budget: the causal mask is enough.
        if kvLength <= tokenBudget {
            return nil
        }

        // Left padding is not supported, so each row's blocks start at position 0.
        let blockCount = kvLength / r
        let pooled =
            cache?.pooledBlocks(ratio: r) { pool($0, starts: $1) }
            ?? pool(
                rawK[0..., ..<(blockCount * r), 0...],
                starts: tokenPositions[0..., .stride(from: 0, to: blockCount * r, by: r), 0...]
            )

        let queries = positions.apply(
            qLayerNorm(q).transposed(0, 2, 1, 3),
            rope: rope,
            mrope: mrope
        )

        // Per block: the sum over heads of relu(q.k).
        var scores = einsum(
            "bhsd,bnd->bsnh",
            queries.asType(.float32),
            pooled.asType(.float32)
        )
        scores = maximum(scores, 0).sum(axis: -1) / Float(headDim).squareRoot()

        // Only blocks fully in the query's past.
        let queryPositions = MLXArray(Int32(offset)) + MLXArray(Int32(0)..<Int32(S))
        let completeBlocks = floorDivide(maximum(queryPositions + 1, 0), r)
        let visible = broadcast(
            MLXArray(Int32(0)..<Int32(blockCount)) .< completeBlocks[0..., .newAxis],
            to: [B, S, blockCount]
        )
        scores = MLX.where(visible, scores, MLXArray(-Float.infinity))

        let k = Swift.min(blockTopK, blockCount)
        let top = stopGradient(argPartition(-scores, kth: k - 1, axis: -1)[.ellipsis, ..<k])
        let picked = takeAlong(visible, top, axis: -1)

        // The tokens of the picked blocks; the others go to a dropped column.
        var tokens =
            top[.ellipsis, .newAxis].asType(.int32) * Int32(r) + MLXArray(Int32(0)..<Int32(r))
        tokens = MLX.where(picked[.ellipsis, .newAxis], tokens, MLXArray(Int32(kvLength)))
        tokens = tokens.reshaped(B, S, -1)
        var keep = MLXArray.zeros([B, S, kvLength + 1], dtype: .bool)
        keep = putAlong(
            keep,
            tokens,
            values: broadcast(MLXArray(true), to: tokens.shape),
            axis: -1
        )
        keep = keep[.ellipsis, ..<kvLength]

        // The reference also keeps each query's own partial block (its `tail`).
        let ownStart = completeBlocks * Int32(r)
        let columns = MLXArray(Int32(0)..<Int32(kvLength))
        let queryColumns = MLXArray(Int32(kvLength - S)..<Int32(kvLength))[0..., .newAxis]
        let own = (columns .>= ownStart[0..., .newAxis]) .&& (columns .<= queryColumns)
        return expandedDimensions(keep .|| own, axis: 1)
    }
}

private final class Qwen4VLAttention: Module {
    let heads: Int
    let kvHeads: Int
    let headDim: Int
    let scale: Float

    // q_proj also carries the output gate.
    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ModuleInfo(key: "q_norm") var qNorm: Qwen4VLRMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: Qwen4VLRMSNorm
    @ModuleInfo(key: "indexer") var indexer: Qwen4VLQSAIndexer
    let rope: RoPE
    let mrope: Qwen4VLMRoPE

    init(_ args: Qwen4VLTextConfiguration) {
        heads = args.attentionHeads
        kvHeads = args.kvHeads
        headDim = args.headDim
        scale = pow(Float(headDim), -0.5)
        let d = args.hiddenSize
        _qProj.wrappedValue = Linear(d, heads * headDim * 2, bias: false)
        _kProj.wrappedValue = Linear(d, kvHeads * headDim, bias: false)
        _vProj.wrappedValue = Linear(d, kvHeads * headDim, bias: false)
        _oProj.wrappedValue = Linear(heads * headDim, d, bias: false)
        _qNorm.wrappedValue = Qwen4VLRMSNorm(dimensions: headDim, eps: args.rmsNormEps)
        _kNorm.wrappedValue = Qwen4VLRMSNorm(dimensions: headDim, eps: args.rmsNormEps)
        _indexer.wrappedValue = Qwen4VLQSAIndexer(args)
        let rotaryDim = Int(Float(args.headDim) * args.partialRotaryFactor)
        rope = RoPE(dimensions: rotaryDim, base: args.ropeTheta)
        mrope = Qwen4VLMRoPE(
            dimensions: rotaryDim,
            base: args.ropeTheta,
            sections: args.mropeSection
        )
        super.init()
    }

    func callAsFunction(
        _ x: MLXArray,
        mask: MLXFast.ScaledDotProductAttentionMaskMode,
        cache: CacheList?,
        positions: Qwen4VLPositions
    ) -> MLXArray {
        let B = x.dim(0)
        let S = x.dim(1)
        // `cache` holds the attention keys and values, then the indexer keys.
        let kvCache = cache?[0]
        let batchIndexerCache = cache?[1] as? Qwen4VLBatchIndexerKeyCache
        let indexerCache = cache.flatMap { list -> Qwen4VLIndexerKeyCache? in
            if batchIndexerCache != nil { return nil }
            guard let keys = list[1] as? Qwen4VLIndexerKeyCache else {
                preconditionFailure(
                    "qwen4_exp attention cache must come from newCache(parameters:)"
                )
            }
            return keys
        }

        let qSplit = qProj(x).reshaped(B, S, heads, -1).split(parts: 2, axis: -1)
        let gate = qSplit[1].reshaped(B, S, -1)
        var queries = qNorm(qSplit[0]).transposed(0, 2, 1, 3)
        var keys = kNorm(kProj(x).reshaped(B, S, kvHeads, -1)).transposed(0, 2, 1, 3)
        let values = vProj(x).reshaped(B, S, kvHeads, -1).transposed(0, 2, 1, 3)

        queries = positions.apply(queries, rope: rope, mrope: mrope)
        keys = positions.apply(keys, rope: rope, mrope: mrope)

        // The sparse mask is causal and has no padding: it replaces `mask`.
        let sparse =
            batchIndexerCache.map { indexer.batched(x, cache: $0, positions: positions) }
            ?? indexer(x, cache: indexerCache, positions: positions)

        let output = attentionWithCacheUpdate(
            queries: queries,
            keys: keys,
            values: values,
            cache: kvCache,
            scale: scale,
            mask: sparse.map { .array($0) } ?? mask
        )
        return oProj(output.transposed(0, 2, 1, 3).reshaped(B, S, -1) * sigmoid(gate))
    }
}

// MARK: - Gated DeltaNet

/// The last `n` steps of `x`; a right-padded row ends at its length.
private func keepLast(_ x: MLXArray, n: Int, lengths: MLXArray?) -> MLXArray {
    guard let lengths else {
        // A copy: a slice would keep all of `x` alive in the cache.
        return contiguous(x[0..., (x.dim(1) - n)...])
    }
    var positions =
        clip(lengths, min: 0, max: x.dim(1) - n)[0..., .newAxis] + MLXArray(Int32(0)..<Int32(n))
    if x.ndim == 3 {
        positions = positions[.ellipsis, .newAxis]
    }
    return takeAlong(x, positions, axis: 1)
}

private final class Qwen4VLGatedDeltaNet: Module {
    let numValueHeads: Int
    let numKeyHeads: Int
    let keyHeadDim: Int
    let valueHeadDim: Int
    let keyDim: Int
    let valueDim: Int
    let convKernelSize: Int
    let convDim: Int

    @ModuleInfo(key: "conv1d") var conv1d: Conv1d
    @ModuleInfo(key: "in_proj_qkv") var inProjQKV: Linear
    @ModuleInfo(key: "in_proj_z") var inProjZ: Linear
    @ModuleInfo(key: "in_proj_b") var inProjB: Linear
    @ModuleInfo(key: "in_proj_a") var inProjA: Linear
    @ParameterInfo(key: "dt_bias") var dtBias: MLXArray
    @ParameterInfo(key: "A_log") var aLog: MLXArray
    @ModuleInfo(key: "norm") var norm: Qwen4VLRMSNormGated
    @ModuleInfo(key: "out_proj") var outProj: Linear

    init(_ args: Qwen4VLTextConfiguration) {
        numValueHeads = args.linearNumValueHeads
        numKeyHeads = args.linearNumKeyHeads
        keyHeadDim = args.linearKeyHeadDim
        valueHeadDim = args.linearValueHeadDim
        keyDim = keyHeadDim * numKeyHeads
        valueDim = valueHeadDim * numValueHeads
        convKernelSize = args.linearConvKernelDim
        convDim = keyDim * 2 + valueDim
        let d = args.hiddenSize

        _conv1d.wrappedValue = Conv1d(
            inputChannels: convDim,
            outputChannels: convDim,
            kernelSize: convKernelSize,
            padding: 0,
            groups: convDim,
            bias: false
        )
        _inProjQKV.wrappedValue = Linear(d, convDim, bias: false)
        _inProjZ.wrappedValue = Linear(d, valueDim, bias: false)
        _inProjB.wrappedValue = Linear(d, numValueHeads, bias: false)
        _inProjA.wrappedValue = Linear(d, numValueHeads, bias: false)
        _dtBias.wrappedValue = MLXArray.ones([numValueHeads])
        _aLog.wrappedValue = MLXArray.zeros([numValueHeads])
        _norm.wrappedValue = Qwen4VLRMSNormGated(
            dimensions: valueHeadDim,
            activation: args.outputGateType,
            eps: args.rmsNormEps
        )
        _outProj.wrappedValue = Linear(valueDim, d, bias: false)
        super.init()
    }

    func callAsFunction(_ x: MLXArray, mask: MLXArray?, cache: ArraysCache?) -> MLXArray {
        let B = x.dim(0)
        let S = x.dim(1)
        var mixedQKV = inProjQKV(x)
        let z = inProjZ(x).reshaped(B, S, numValueHeads, valueHeadDim)
        let b = inProjB(x)
        let a = inProjA(x)

        let convState =
            cache?[0] ?? MLXArray.zeros([B, convKernelSize - 1, convDim], dtype: x.dtype)
        if let mask {
            mixedQKV = MLX.where(
                mask[.ellipsis, .newAxis],
                mixedQKV,
                MLXArray(0, dtype: mixedQKV.dtype)
            )
        }
        let convInput = concatenated([convState, mixedQKV], axis: 1)
        if let cache {
            cache[0] = keepLast(convInput, n: convKernelSize - 1, lengths: cache.currentLengths)
        }
        let convOut = silu(conv1d(convInput))

        let qkv = MLX.split(convOut, indices: [keyDim, 2 * keyDim], axis: -1)
        var q = qkv[0].reshaped(B, S, numKeyHeads, keyHeadDim)
        var k = qkv[1].reshaped(B, S, numKeyHeads, keyHeadDim)
        let v = qkv[2].reshaped(B, S, numValueHeads, valueHeadDim)

        // normalize_qk: rmsNorm adds eps to mean(x^2), the reference l2norm to sum(x^2).
        let invScale = pow(Float(keyHeadDim), -0.5)
        let qkEps = 1e-6 * invScale * invScale
        q =
            MLXArray(invScale * invScale).asType(q.dtype)
            * MLXFast.rmsNorm(q, weight: .mlxNone, eps: qkEps)
        k = MLXArray(invScale).asType(k.dtype) * MLXFast.rmsNorm(k, weight: .mlxNone, eps: qkEps)

        let (out, state) = gatedDeltaUpdate(
            q: q,
            k: k,
            v: v,
            a: a,
            b: b,
            aLog: aLog,
            dtBias: dtBias,
            state: cache?[1],
            mask: mask,
            useKernel: !training
        )
        if let cache {
            cache[1] = state
            cache.advance(S)
        }

        return outProj(norm(out, gate: z).reshaped(B, S, -1))
    }
}

// MARK: - MoE

private final class Qwen4VLMLP: Module, UnaryLayer {
    @ModuleInfo(key: "gate_proj") var gateProj: Linear
    @ModuleInfo(key: "up_proj") var upProj: Linear
    @ModuleInfo(key: "down_proj") var downProj: Linear

    init(dimensions: Int, hiddenDimensions: Int) {
        _gateProj.wrappedValue = Linear(dimensions, hiddenDimensions, bias: false)
        _upProj.wrappedValue = Linear(dimensions, hiddenDimensions, bias: false)
        _downProj.wrappedValue = Linear(hiddenDimensions, dimensions, bias: false)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        downProj(silu(gateProj(x)) * upProj(x))
    }
}

private final class Qwen4VLSparseMoeBlock: Module, UnaryLayer {
    let topK: Int

    @ModuleInfo(key: "gate") var gate: Linear
    @ModuleInfo(key: "switch_mlp") var switchMLP: SwitchGLU
    @ModuleInfo(key: "shared_expert") var sharedExpert: Qwen4VLMLP
    @ModuleInfo(key: "shared_expert_gate") var sharedExpertGate: Linear

    init(_ args: Qwen4VLTextConfiguration) {
        topK = args.numExpertsPerTok
        _gate.wrappedValue = Linear(args.hiddenSize, args.numExperts, bias: false)
        _switchMLP.wrappedValue = SwitchGLU(
            inputDims: args.hiddenSize,
            hiddenDims: args.moeIntermediateSize,
            numExperts: args.numExperts
        )
        _sharedExpert.wrappedValue = Qwen4VLMLP(
            dimensions: args.hiddenSize,
            hiddenDimensions: args.sharedExpertIntermediateSize
        )
        _sharedExpertGate.wrappedValue = Linear(args.hiddenSize, 1, bias: false)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let logits = gate(x.asType(.float32))
        let indices = stopGradient(
            argPartition(-logits, kth: topK - 1, axis: -1)[.ellipsis, ..<topK]
        )
        // The softmax of the top-k logits: the reference's renormalized top-k.
        let weights = softmax(takeAlong(logits, indices, axis: -1), axis: -1)
        let routed = (switchMLP(x, indices) * weights[.ellipsis, .newAxis]).sum(axis: -2)
            .asType(x.dtype)
        return routed + sigmoid(sharedExpertGate(x)) * sharedExpert(x)
    }
}

// MARK: - Hyper-connections

private final class Qwen4VLGatedResidual: Module {
    let hc: Int
    let d: Int
    let lowrank: Int
    let useCombine: Bool

    @ModuleInfo(key: "hc_norm") var hcNorm: Qwen4VLRMSNorm
    // The last hc rows are the checkpoint's block inject: one matmul for both.
    @ModuleInfo(key: "input_mix_weight_down") var inputMixWeightDown: Linear
    @ModuleInfo(key: "input_mix_weight_up") var inputMixWeightUp: Linear

    init(_ args: Qwen4VLTextConfiguration, useCombine: Bool = true) {
        hc = args.hcCount
        d = args.hiddenSize
        lowrank = args.hcLowrank
        self.useCombine = useCombine
        let hcDim = hc * d
        _hcNorm.wrappedValue = Qwen4VLRMSNorm(
            dimensions: hcDim,
            groupSize: d,
            eps: args.rmsNormEps
        )
        _inputMixWeightDown.wrappedValue = Linear(
            hcDim,
            lowrank + (useCombine ? hc : 0),
            bias: false
        )
        _inputMixWeightUp.wrappedValue = Linear(lowrank, hcDim, bias: false)
        super.init()
    }

    /// The mixed streams `[..., d]` and, with `useCombine`, the per-stream inject `[..., hc]`.
    func callAsFunction(_ hyper: MLXArray) -> (mixed: MLXArray, inject: MLXArray?) {
        let normed = hcNorm(hyper)
        let down = inputMixWeightDown(normed)
        var w = silu(down[.ellipsis, ..<lowrank] / Float(hc))
        w = sigmoid(inputMixWeightUp(w))
        let prefix = Array(w.shape.dropLast())
        w = w.reshaped(prefix + [hc, d])
        let mixed = (w * normed.reshaped(prefix + [hc, d])).mean(axis: -2)
        guard useCombine else { return (mixed, nil) }
        return (mixed, 2 * sigmoid(down[.ellipsis, lowrank...] / Float(hc)))
    }
}

/// Add `x` to every hyper-connection stream, scaled per stream.
private func injectResidual(_ hyper: MLXArray, _ x: MLXArray, _ inject: MLXArray) -> MLXArray {
    hyper
        + (x[.ellipsis, .newAxis, 0...] * inject[.ellipsis, .newAxis])
        .reshaped(Array(x.shape.dropLast()) + [-1])
}

// MARK: - N-gram embedding (PLE)

/// splitmix64 and the n-gram hash constants, with Python's arbitrary-precision math as
/// wrapping `UInt64` arithmetic.
private enum Qwen4VLNGramHash {
    static let gamma: UInt64 = 0x9E37_79B9_7F4A_7C15
    static let m1: UInt64 = 0xBF58_476D_1CE4_E5B9
    static let m2: UInt64 = 0x94D0_49BB_1331_11EB
    static let layerSeedPrime = 10007

    static func splitmix64(_ value: UInt64) -> UInt64 {
        var v = value &+ gamma
        v = (v ^ (v >> 30)) &* m1
        v = (v ^ (v >> 27)) &* m2
        return v ^ (v >> 31)
    }

    /// Odd hash multipliers, small enough that `token * multiplier` fits in int64.
    static func multipliers(vocabularySize: Int, ngramSize: Int, seed: Int) -> [Int64] {
        let half = UInt64(Swift.max(1, Int.max / Swift.max(vocabularySize, 1) / 2))
        let seed = UInt64(bitPattern: Int64(seed))
        return (0..<ngramSize).map { i in
            Int64(2 * (splitmix64(seed &+ gamma &* UInt64(i + 1)) % half) + 1)
        }
    }

    static func isPrime(_ v: Int) -> Bool {
        if v < 2 { return false }
        if v % 2 == 0 { return v == 2 }
        var d = 3
        while d * d <= v {
            if v % d == 0 { return false }
            d += 2
        }
        return true
    }

    /// The primes from `start` on, skipping the first `skip` of them.
    static func primes(from start: Int, skipping skip: Int, count: Int) -> [Int] {
        var result: [Int] = []
        var seen = 0
        var candidate = start
        while result.count < count {
            if isPrime(candidate) {
                if seen >= skip { result.append(candidate) }
                seen += 1
            }
            candidate += 1
        }
        return result
    }
}

/// N-gram hash tables, one per head.
private final class Qwen4VLNGramEmbedding: Module {
    let ngramSize: Int
    let headsPerNgram: Int
    let ngramHeads: Int
    let eosTokenId: Int
    let headVocabSizes: [Int]

    // One table per head keeps each checkpoint file small (~6 GB in bf16).
    @ModuleInfo(key: "ngram_embedding") var ngramEmbedding: [Embedding]

    // Not parameters: rebuilt from the config, checked in `prepareCheckpoint`.
    let _mults: MLXArray
    let _sizes: MLXArray
    let _offsets: MLXArray

    init(_ args: Qwen4VLTextConfiguration, pleLayerIndex: Int) {
        ngramSize = args.ngramSize
        headsPerNgram = args.headsPerNgram
        ngramHeads = (ngramSize - 1) * headsPerNgram
        eosTokenId = args.eosTokenId
        let headDim = args.pleEmbedDim / ngramHeads

        // Head g of all layers takes the (g+1)-th prime from ngram_vocab_size_base on.
        let sizes = Qwen4VLNGramHash.primes(
            from: args.ngramVocabSizeBase,
            skipping: pleLayerIndex * ngramHeads,
            count: ngramHeads
        )
        headVocabSizes = sizes
        _ngramEmbedding.wrappedValue = sizes.map {
            Embedding(embeddingCount: $0, dimensions: headDim)
        }

        let multipliers = Qwen4VLNGramHash.multipliers(
            vocabularySize: args.vocabularySize,
            ngramSize: ngramSize,
            seed: args.seed + Qwen4VLNGramHash.layerSeedPrime * pleLayerIndex
        )
        _mults = MLXArray(multipliers)
        _sizes = MLXArray(sizes.map(Int64.init))
        _offsets = MLXArray(sizes.indices.map { Int64(sizes[..<$0].reduce(0, +)) })
        super.init()
    }

    /// x[t], x[t-1], ... for the new tokens; `history` starts with the n-1 tokens
    /// before them. Older tokens past an EOS read as EOS.
    private func ngramTokens(_ history: MLXArray) -> [MLXArray] {
        let n = ngramSize
        let new = history.dim(1) - (n - 1)
        // HF's `_shift_right_ignore_eos`, at the new positions only.
        var tokens = [history[0..., (n - 1)...], history[0..., (n - 2)..<(n - 2 + new)]]
        for s in 2..<n {
            let older = history[0..., (n - 1 - s)..<(n - 1 - s + new)]
            tokens.append(
                MLX.where(tokens.last! .== eosTokenId, MLXArray(Int64(eosTokenId)), older)
            )
        }
        return tokens
    }

    func callAsFunction(_ ids: MLXArray, cache: ArraysCache?) -> MLXArray {
        let n = ngramSize
        // Slot 3 holds `token ^ eos`: XOR with eos again gives the token, and the
        // zeros that batching puts in a new row read as EOS (no tokens yet).
        let previous =
            cache?[3].map { $0 ^ eosTokenId }
            ?? MLXArray.full(
                [ids.dim(0), n - 1],
                values: MLXArray(eosTokenId),
                dtype: ids.dtype
            )
        let history = concatenated([previous, ids], axis: 1)
        if let cache {
            cache[3] = keepLast(history, n: n - 1, lengths: cache.currentLengths) ^ eosTokenId
        }

        let tokens = ngramTokens(history.asType(.int64))

        // Step s gives the hash of the (s+1)-gram.
        var mixed = tokens[0] * _mults[0]
        var rows: [MLXArray] = []
        for s in 1..<n {
            mixed = mixed ^ (tokens[s] * _mults[s])
            let lo = (s - 1) * headsPerNgram
            rows.append(mixed[.ellipsis, .newAxis] % _sizes[lo..<(lo + headsPerNgram)])
        }
        let hashed = concatenated(rows, axis: -1)

        return concatenated(
            ngramEmbedding.enumerated().map { h, table in table(hashed[.ellipsis, h]) },
            axis: -1
        )
    }

    /// The constant a checkpoint stores under `name`, rebuilt from the config.
    func rebuiltConstant(_ name: String) -> MLXArray? {
        switch name {
        case "layer_multipliers": _mults
        case "ngram_heads_vocab_sizes": _sizes
        case "ngram_heads_offsets": _offsets
        default: nil
        }
    }
}

private final class Qwen4VLPLELayer: Module {
    let d: Int
    let hc: Int
    let shortConvStateLength: Int

    @ModuleInfo(key: "ple_embedding") var pleEmbedding: Qwen4VLNGramEmbedding
    @ModuleInfo(key: "key_proj") var keyProj: Linear
    @ModuleInfo(key: "value_proj") var valueProj: Linear
    @ModuleInfo(key: "norm_key") var normKey: Qwen4VLRMSNorm
    @ModuleInfo(key: "norm_query") var normQuery: Qwen4VLRMSNorm
    @ModuleInfo(key: "norm_conv") var normConv: Qwen4VLRMSNorm
    @ModuleInfo(key: "conv1d") var conv1d: Conv1d

    init(_ args: Qwen4VLTextConfiguration, pleLayerIndex: Int) {
        d = args.hiddenSize
        hc = args.hcCount
        let hcDim = d * hc
        let k = args.pleConvKernelSize
        let dilation = args.ngramSize
        shortConvStateLength = (k - 1) * dilation
        _pleEmbedding.wrappedValue = Qwen4VLNGramEmbedding(args, pleLayerIndex: pleLayerIndex)
        _keyProj.wrappedValue = Linear(args.pleEmbedDim, hcDim, bias: false)
        _valueProj.wrappedValue = Linear(args.pleEmbedDim, d, bias: false)
        _normKey.wrappedValue = Qwen4VLRMSNorm(
            dimensions: hcDim,
            groupSize: d,
            eps: args.rmsNormEps
        )
        _normQuery.wrappedValue = Qwen4VLRMSNorm(
            dimensions: hcDim,
            groupSize: d,
            eps: args.rmsNormEps
        )
        _normConv.wrappedValue = Qwen4VLRMSNorm(
            dimensions: hcDim,
            groupSize: d,
            eps: args.rmsNormEps
        )
        _conv1d.wrappedValue = Conv1d(
            inputChannels: hcDim,
            outputChannels: hcDim,
            kernelSize: k,
            dilation: dilation,
            groups: hcDim,
            bias: false
        )
        super.init()
    }

    private func shortConv(_ x: MLXArray, cache: ArraysCache?) -> MLXArray {
        let n = shortConvStateLength
        let state = cache?[2] ?? MLXArray.zeros([x.dim(0), n, x.dim(-1)], dtype: x.dtype)
        let full = concatenated([state, x], axis: 1)
        if let cache {
            cache[2] = keepLast(full, n: n, lengths: cache.currentLengths)
        }
        return silu(conv1d(full))
    }

    func callAsFunction(
        _ hidden: MLXArray,
        ids: MLXArray,
        cache: ArraysCache?,
        mask: MLXArray?
    ) -> MLXArray {
        var ids = ids
        if let mask {
            // Padding reads as EOS, like the start of a prompt.
            ids = MLX.where(mask, ids, MLXArray(pleEmbedding.eosTokenId, dtype: ids.dtype))
        }
        let embedding = pleEmbedding(ids, cache: cache)

        let prefix = Array(hidden.shape.dropLast())
        let key = normKey(keyProj(embedding)).reshaped(prefix + [hc, d])
        let value = valueProj(embedding)
        let query = normQuery(hidden).reshaped(prefix + [hc, d])

        var gate = (key * query).sum(axis: -1, keepDims: true) / Float(d).squareRoot()
        gate = sqrt(maximum(abs(gate), Float(1e-6))) * sign(gate)
        var gated = (sigmoid(gate) * value[.ellipsis, .newAxis, 0...]).reshaped(prefix + [-1])
        if let mask {
            gated = MLX.where(mask[.ellipsis, .newAxis], gated, MLXArray(0, dtype: gated.dtype))
        }

        return gated + shortConv(normConv(gated), cache: cache)
    }
}

// MARK: - Model

private final class Qwen4VLDecoderLayer: Module {
    let isLinear: Bool

    @ModuleInfo(key: "linear_attn") var linearAttn: Qwen4VLGatedDeltaNet?
    @ModuleInfo(key: "self_attn") var selfAttn: Qwen4VLAttention?
    @ModuleInfo(key: "mlp") var mlp: Qwen4VLSparseMoeBlock
    @ModuleInfo(key: "ple") var ple: Qwen4VLPLELayer?
    @ModuleInfo(key: "attn_hyper_connection") var attnHyperConnection: Qwen4VLGatedResidual
    @ModuleInfo(key: "mlp_hyper_connection") var mlpHyperConnection: Qwen4VLGatedResidual

    init(_ args: Qwen4VLTextConfiguration, layerIndex: Int) {
        isLinear = args.layerTypes[layerIndex] == "linear_attention"
        if isLinear {
            _linearAttn.wrappedValue = Qwen4VLGatedDeltaNet(args)
        } else {
            _selfAttn.wrappedValue = Qwen4VLAttention(args)
        }
        _mlp.wrappedValue = Qwen4VLSparseMoeBlock(args)
        // `ple_layer_ids` counts layers from 1.
        if let pleIndex = args.pleLayerIds.firstIndex(of: layerIndex + 1) {
            _ple.wrappedValue = Qwen4VLPLELayer(args, pleLayerIndex: pleIndex)
        }
        _attnHyperConnection.wrappedValue = Qwen4VLGatedResidual(args)
        _mlpHyperConnection.wrappedValue = Qwen4VLGatedResidual(args)
        super.init()
    }

    func callAsFunction(
        _ h: MLXArray,
        mask: MLXFast.ScaledDotProductAttentionMaskMode,
        convMask: MLXArray?,
        cache: KVCache?,
        ids: MLXArray,
        positions: Qwen4VLPositions
    ) -> MLXArray {
        var h = h
        if isLinear {
            let cache = cache.map { cache -> ArraysCache in
                guard let arrays = cache as? ArraysCache else {
                    preconditionFailure(
                        "qwen4_exp linear cache must come from newCache(parameters:)"
                    )
                }
                return arrays
            }
            if let ple {
                h = h + ple(h, ids: ids, cache: cache, mask: convMask)
            }
            let (x, inject) = attnHyperConnection(h)
            h = injectResidual(h, linearAttn!(x, mask: convMask, cache: cache), inject!)
        } else {
            let cache = cache.map { cache -> CacheList in
                guard let list = cache as? CacheList else {
                    preconditionFailure(
                        "qwen4_exp attention cache must come from newCache(parameters:)"
                    )
                }
                return list
            }
            let (x, inject) = attnHyperConnection(h)
            h = injectResidual(
                h,
                selfAttn!(x, mask: mask, cache: cache, positions: positions),
                inject!
            )
        }

        let (x, inject) = mlpHyperConnection(h)
        return injectResidual(h, mlp(x), inject!)
    }
}

private final class Qwen4VLModelInner: Module {
    let hc: Int
    let firstAttention: Int
    let firstLinear: Int

    @ModuleInfo(key: "embed_tokens") var embedTokens: Embedding
    let layers: [Qwen4VLDecoderLayer]
    // No final norm: the mixer normalizes the streams before it merges them.
    @ModuleInfo(key: "hyper_connection_mixer") var hyperConnectionMixer: Qwen4VLGatedResidual
    @ModuleInfo(key: "vision_tower") var visionTower: Qwen4VLVisionModel?
    /// D-140 (experimental): a recurrent-depth sidecar and how many core passes to run.
    var loop: Qwen4LoopAdapter?
    var loopPasses = 1

    init(_ args: Qwen4VLTextConfiguration, vision: Qwen4VLVisionConfiguration?) {
        hc = args.hcCount
        firstAttention = args.layerTypes.firstIndex(of: "full_attention")!
        firstLinear = args.layerTypes.firstIndex(of: "linear_attention")!
        _embedTokens.wrappedValue = Embedding(
            embeddingCount: args.vocabularySize,
            dimensions: args.hiddenSize
        )
        layers = (0..<args.hiddenLayers).map { Qwen4VLDecoderLayer(args, layerIndex: $0) }
        _hyperConnectionMixer.wrappedValue = Qwen4VLGatedResidual(args, useCombine: false)
        if let vision {
            _visionTower.wrappedValue = Qwen4VLVisionModel(vision)
        }
        super.init()
    }

    /// Where the next text goes: one past the largest position so far.
    func nextPosition(cache: [KVCache]?) -> Int {
        ((cache?[firstAttention] as? CacheList)?[1] as? Qwen4VLIndexerKeyCache)?.nextPosition ?? 0
    }

    /// `embeddings` replace the token embeddings (image rows spliced in); `grid` gives their
    /// (t, h, w) positions [B, S, 3] and the position after them. Text without them continues
    /// from the cache.
    func callAsFunction(
        _ ids: MLXArray,
        cache: [KVCache]?,
        embeddings: MLXArray? = nil,
        grid: (positions: MLXArray, next: Int)? = nil
    ) -> MLXArray {
        var h = embeddings ?? embedTokens(ids)
        // TRIAL (D-038): a batch keeps each row's position in its own indexer row.
        let rowStarts = ((cache?[firstAttention] as? CacheList)?[1] as? Qwen4VLBatchIndexerKeyCache)?
            .rows.map(\.nextPosition)
        precondition(rowStarts == nil || grid == nil, "qwen4_exp batches text only")
        let start = rowStarts?.max() ?? nextPosition(cache: cache)
        let positions =
            grid.map { Qwen4VLPositions(textStart: start, grid: $0.positions, next: $0.next) }
            ?? Qwen4VLPositions(
                textStart: start, grid: nil, next: start + h.dim(1), rowStarts: rowStarts)

        // Each kind of layer shares the mask of its first layer.
        let attentionCache = (cache?[firstAttention] as? CacheList)?[0]
        let mask = createAttentionMask(h: h, cache: attentionCache)
        // The deltanet and PLE must skip the padding.
        let convMask = (cache?[firstLinear] as? ArraysCache)?.makeMask(N: h.dim(1))

        h = tiled(h, repetitions: [1, 1, hc])
        func run(_ i: Int, _ x: MLXArray, _ slot: Int) -> MLXArray {
            layers[i](x, mask: mask, convMask: convMask, cache: cache?[slot], ids: ids, positions: positions)
        }
        guard let loop, loopPasses > 1 else {
            for i in layers.indices { h = run(i, h, i) }
            return hyperConnectionMixer(h).mixed
        }
        // D-140 (experimental): recurrent depth. Extra passes use the cache slots after the
        // model's own, `loopPasses - 1` runs of the core's layers.
        let core = loop.core
        for i in 0..<core.lowerBound { h = run(i, h, i) }
        let anchor = h
        for i in core { h = run(i, h, i) }
        var previous = h
        for p in 1..<loopPasses {
            var x = loop.entry(anchor: anchor, state: previous, pass: p)
            for (j, i) in core.enumerated() {
                x = loop.mix(x, previous: previous, layer: i, pass: p)
                x = run(i, x, layers.count + (p - 1) * core.count + j)
            }
            previous = x
        }
        h = previous
        for i in core.upperBound..<layers.count { h = run(i, h, i) }
        return hyperConnectionMixer(h).mixed
    }
}

public final class Qwen4VLModel: Module, LLMModel, VLMModel, KVCacheDimensionProvider {
    public let vocabularySize: Int
    public let kvHeads: [Int]

    let configuration: Qwen4VLTextConfiguration
    let imageTokenId: Int
    @ModuleInfo(key: "model") private var model: Qwen4VLModelInner
    @ModuleInfo(key: "lm_head") private var lmHead: Linear?

    public init(_ args: Qwen4VLConfiguration) {
        let text = args.text
        configuration = text
        imageTokenId = args.imageTokenId
        vocabularySize = text.vocabularySize
        kvHeads = Array(repeating: text.kvHeads, count: text.hiddenLayers)
        _model.wrappedValue = Qwen4VLModelInner(text, vision: args.vision)
        if !text.tieWordEmbeddings {
            _lmHead.wrappedValue = Linear(text.hiddenSize, text.vocabularySize, bias: false)
        }
        // Prompt cache files name the indexer key cache.
        Qwen4VLIndexerKeyCache.register()
        super.init()
    }

    public func callAsFunction(_ inputs: MLXArray, cache: [KVCache]?) -> MLXArray {
        logits(model(inputs, cache: cache))
    }

    private func logits(_ out: MLXArray) -> MLXArray {
        if let lmHead {
            return lmHead(out)
        }
        return model.embedTokens.asLinear(out)
    }

    // MARK: Image input (MLX-Minions)

    /// Text prompts prefill as `LLMModel`'s default does; a prompt with images is embedded
    /// with the vision rows spliced in, then prefilled in chunks at its (t, h, w) positions.
    public func prepare(
        _ input: LMInput,
        cache: [KVCache],
        state: LMOutput.State?,
        prefill: PrefillParameters
    ) throws -> PrepareResult {
        guard let image = input.image, let tower = model.visionTower else {
            return try prepareText(input, cache: cache, state: state, prefill: prefill)
        }
        let ids = input.text.tokens.ndim == 1 ? input.text.tokens[.newAxis, 0...] : input.text.tokens
        guard ids.dim(0) == 1 else {
            throw VLMError.processing("qwen4_moe: one prompt at a time with images")
        }
        let tokens = ids[0].asArray(Int.self)

        // One image per frame entry: its patches in order, merged to (h / m) x (w / m) rows.
        guard let frames = image.frames, !frames.isEmpty else {
            throw VLMError.processing("qwen4_moe: the image has no grid")
        }
        var rows: [MLXArray] = []
        var grids: [(h: Int, w: Int)] = []
        var first = 0
        for frame in frames {
            guard frame.t == 1 else {
                throw VLMError.processing("qwen4_moe: video input is not supported")
            }
            let count = frame.product
            rows.append(tower(image.pixels[first..<(first + count)], gridH: frame.h, gridW: frame.w))
            grids.append((frame.h / tower.merge, frame.w / tower.merge))
            first += count
        }
        var embeddings = model.embedTokens(ids)
        embeddings = try Self.splice(
            embeddings,
            tokens: tokens,
            rows: concatenated(rows).asType(embeddings.dtype),
            tokenId: imageTokenId
        )

        let deltas = try Self.imageDeltas(tokens: tokens, grids: grids, tokenId: imageTokenId)
        let base = model.nextPosition(cache: cache)
        var flat = [Int32]()
        flat.reserveCapacity(tokens.count * 3)
        for (t, d) in deltas.enumerated() {
            for a in 0..<3 { flat.append(Int32(base + t + d[a])) }
        }
        let positions = MLXArray(flat, [1, tokens.count, 3])

        let total = tokens.count
        let step = Swift.max(prefill.resolvedStepSize(), 1)
        var output: MLXArray?
        var start = 0
        while start < total {
            let end = Swift.min(start + step, total)
            let last = deltas[end - 1]
            let next = base + end - 1 + Swift.max(last[0], last[1], last[2]) + 1
            let hidden = model(
                ids[0..., start..<end],
                cache: cache.isEmpty ? nil : cache,
                embeddings: embeddings[0..., start..<end, 0...],
                grid: (positions[0..., start..<end, 0...], next)
            )
            if end == total {
                output = logits(hidden[0..., (-1)..., 0...])
            } else {
                asyncEval(cache)
            }
            start = end
        }
        return .logits(LMOutput(logits: output!))
    }

    /// `LLMModel`'s default prepare: chunks of the prefill step, leaving one token.
    private func prepareText(
        _ input: LMInput,
        cache: [KVCache],
        state: LMOutput.State?,
        prefill: PrefillParameters
    ) throws -> PrepareResult {
        let stepSize = prefill.resolvedStepSize()
        // VLM processors hand back [1, S]; `LLMModel`'s path (and the iterator) take [S].
        var y = input.text
        if y.tokens.ndim == 2, y.tokens.dim(0) == 1 {
            y = LMInput.Text(tokens: y.tokens[0], mask: y.mask.map { $0[0] })
        }
        let total = y.tokens.size
        guard total > stepSize else { return .tokens(y) }
        var processed = 0
        try withPreparedCache(cache, lengths: y.sequenceLengths) {
            var state: LMOutput.State? = state
            processed = try prefill.forEachChunk(
                total: total,
                reserving: prefill.chunking == .remainder ? stepSize : 1
            ) { range in
                let output = self(y[.newAxis, range], cache: cache.isEmpty ? nil : cache, state: state)
                state = output.state
                asyncEval(cache)
            }
            if processed > 0 { eval(cache) }
        }
        return .tokens(y[processed...])
    }

    /// The token embeddings with each image token's row replaced, in order.
    static func splice(_ h: MLXArray, tokens: [Int], rows: MLXArray, tokenId: Int) throws -> MLXArray {
        var parts: [MLXArray] = []
        var row = 0
        var i = 0
        while i < tokens.count {
            var j = i
            let isImage = tokens[i] == tokenId
            while j < tokens.count, (tokens[j] == tokenId) == isImage { j += 1 }
            if isImage {
                guard row + (j - i) <= rows.dim(0) else {
                    throw VLMError.processing("qwen4_moe: more image tokens than image rows")
                }
                parts.append(rows[row..<(row + j - i)][.newAxis])
                row += j - i
            } else {
                parts.append(h[0..., i..<j, 0...])
            }
            i = j
        }
        guard row == rows.dim(0) else {
            throw VLMError.processing("qwen4_moe: \(rows.dim(0) - row) image rows have no token")
        }
        return concatenated(parts, axis: 1)
    }

    /// Each token's position minus its index on the three axes (HF `get_rope_index`).
    static func imageDeltas(tokens: [Int], grids: [(h: Int, w: Int)], tokenId: Int) throws
        -> [[Int]]
    {
        var deltas = [[Int]](repeating: [0, 0, 0], count: tokens.count)
        var starts: [Int] = []
        for i in tokens.indices where tokens[i] == tokenId && (i == 0 || tokens[i - 1] != tokenId) {
            starts.append(i)
        }
        guard starts.count == grids.count else {
            throw VLMError.processing(
                "qwen4_moe: the prompt has \(starts.count) images, not \(grids.count)"
            )
        }
        var shift = 0
        var end = 0
        for (start, grid) in zip(starts, grids) {
            for t in end..<start { deltas[t] = [shift, shift, shift] }
            let pos = start + shift
            for k in 0..<(grid.h * grid.w) {
                let index = start + k
                deltas[index] = [pos - index, pos + k / grid.w - index, pos + k % grid.w - index]
            }
            end = start + grid.h * grid.w
            shift = pos + Swift.max(grid.h, grid.w) - end
        }
        for t in end..<tokens.count { deltas[t] = [shift, shift, shift] }
        return deltas
    }

    /// Attention layers keep a `CacheList` of their keys and values, then the indexer keys.
    /// Linear layers keep the deltanet conv and recurrent state; a PLE layer adds its conv
    /// state and n-gram context.
    ///
    /// - Throws: `KVCacheConfigurationError.incompatibleCapacity` for a bounded KV cache:
    ///   the QSA indexer needs every past key.
    public func newCache(parameters: GenerateParameters?) throws -> [KVCache] {
        // `effectiveKVCacheCapacity()` is package-only; a bounded cache is set by these two.
        if let capacity = parameters?.maxKVSize ?? parameters?.kvCache?.capacity?.maxTokens {
            throw KVCacheConfigurationError.incompatibleCapacity(
                expected: capacity,
                count: model.layers.count { !$0.isLinear }
            )
        }
        func make(_ layer: Qwen4VLDecoderLayer) -> KVCache {
            if layer.isLinear {
                return ArraysCache(size: layer.ple == nil ? 2 : 4)
            }
            return CacheList(KVCacheSimple(), Qwen4VLIndexerKeyCache())
        }
        var caches = model.layers.map(make)
        if let loop = model.loop, model.loopPasses > 1 {
            for _ in 1..<model.loopPasses {
                caches += loop.core.map { make(model.layers[$0]) }
            }
        }
        return caches
    }

    /// D-140 (experimental): run the core `passes` times with `adapter` (nil or 1: stock).
    /// `passes` must be the bundle's own (its per-pass gates are folded for that depth).
    public func setLoop(_ adapter: Qwen4LoopAdapter?, passes: Int) throws {
        if let adapter, passes > 1, passes != adapter.meta.numPasses {
            throw Qwen4LoopAdapter.LoadError("this bundle is folded for \(adapter.meta.numPasses) passes")
        }
        model.loop = adapter
        model.loopPasses = adapter == nil ? 1 : passes
    }

    public var loopShape: (hcCount: Int, hiddenSize: Int, layers: Int) {
        (configuration.hcCount, configuration.hiddenSize, configuration.hiddenLayers)
    }

    // Not in this text-only port: the MTP head and the vision tower.
    public var excludedCheckpointNamespaces: [String] {
        ["mtp", "model.mtp", "model.visual", "visual", "vision_tower"]
    }

    public func sanitize(weights: [String: MLXArray]) throws -> [String: MLXArray] {
        try prepareCheckpoint(.init(weights: weights)).weights
    }

    public func prepareCheckpoint(_ checkpoint: ModelCheckpoint) throws -> ModelCheckpoint {
        // HF and mlx-vlm (flat layout, `shards.{i}` n-gram names) store these norms as
        // `w` for a `1 + w` scale; other checkpoints already hold `1 + w`.
        let fold = checkpoint.weights.keys.contains { key in
            key.hasPrefix("model.language_model.")
                || (key.hasPrefix("language_model.") && key.contains(".ngram_embedding.shards."))
        }

        var checkpoint = try checkpoint.mapNames(Self.checkpointName)
        // As MLXLMCommon's package-only `filterLMHeadWeights`.
        var weights = checkpoint.weights
        if configuration.tieWordEmbeddings {
            weights = weights.filter { key, _ in !key.split(separator: ".").contains("lm_head") }
        }

        for key in weights.keys.sorted() {
            let value = weights[key]!

            // The n-gram hash constants: check them against the config, then drop.
            if Self.ngramConstants.contains(where: { key.hasSuffix($0) }) {
                try checkNGramConstant(key, value: value)
                weights[key] = nil
                continue
            }

            // The experts stack as (E, out, in); gate_up_proj holds gate, then up.
            if key.hasSuffix("mlp.experts.gate_up_proj") {
                let base = key.dropLast("experts.gate_up_proj".count)
                let mid = value.dim(-2) / 2
                weights[key] = nil
                weights["\(base)switch_mlp.gate_proj.weight"] = value[.ellipsis, ..<mid, 0...]
                weights["\(base)switch_mlp.up_proj.weight"] = value[.ellipsis, mid..., 0...]
                continue
            }
            if key.hasSuffix("mlp.experts.down_proj") {
                let base = key.dropLast("experts.down_proj".count)
                weights[key] = nil
                weights["\(base)switch_mlp.down_proj.weight"] = value
                continue
            }

            // torch (C, 1, K) to mlx (C, K, 1); a converted weight has shape[1] > 1.
            if key.hasSuffix("conv1d.weight"), value.ndim == 3, value.dim(1) == 1 {
                weights[key] = value.transposed(0, 2, 1)
            }
            if fold, Self.foldOne.contains(where: { key.hasSuffix($0) }) {
                weights[key] = value + MLXArray(1, dtype: value.dtype)
            }
        }

        // Merge the checkpoint's block inject into the mix down.
        for key in weights.keys.sorted() where key.hasSuffix("block_inject_weight.weight") {
            let prefix = key.dropLast("block_inject_weight.weight".count)
            let down = "\(prefix)input_mix_weight_down"
            let inject = "\(prefix)block_inject_weight"
            try Self.moveQuantization(&checkpoint, from: [down, inject], to: [down])
            Self.mergeLinears(&weights, [down, inject], target: down)
        }

        // The checkpoint has equal row shards; the model keeps one table per head.
        for key in weights.keys.sorted() where key.hasSuffix("ngram_embedding.shards.0.weight") {
            let prefix = String(key.dropLast("shards.0.weight".count))
            let count = weights.keys.count {
                $0.hasPrefix("\(prefix)shards.") && $0.hasSuffix(".weight")
            }
            let sizes = try ngramEmbedding(forKey: key).headVocabSizes
            try Self.moveQuantization(
                &checkpoint,
                from: (0..<count).map { "\(prefix)shards.\($0)" },
                to: sizes.indices.map { "\(prefix)\($0)" }
            )
            // A quantized table splits its scales and biases by the same rows.
            for name in ["weight", "scales", "biases"]
            where weights["\(prefix)shards.0.\(name)"] != nil {
                let shards = try (0..<count).map { i in
                    guard let shard = weights.removeValue(forKey: "\(prefix)shards.\(i).\(name)")
                    else {
                        throw ModelFactoryError.invalidConfiguration(
                            "qwen4_exp: missing \(prefix)shards.\(i).\(name)"
                        )
                    }
                    return shard
                }
                for (h, table) in try Self.splitRows(shards, sizes: sizes).enumerated() {
                    weights["\(prefix)\(h).\(name)"] = table
                }
            }
        }

        checkpoint.weights = weights
        return checkpoint
    }

    // Norms stored as `w` for a `1 + w` scale; `linear_attn.norm` is not one.
    private static let foldOne = [
        "q_layernorm.weight", "k_layernorm.weight", "q_norm.weight", "k_norm.weight",
        "hc_norm.weight", "norm_key.weight", "norm_query.weight", "norm_conv.weight",
    ]

    private static let ngramConstants = [
        "ple_embedding.layer_multipliers", "ple_embedding.ngram_heads_vocab_sizes",
        "ple_embedding.ngram_heads_offsets",
    ]

    /// The model name of a checkpoint tensor or layer, or `nil` to drop it.
    private static func checkpointName(_ name: String) -> String? {
        if name.hasPrefix("mtp.") || name.hasPrefix("model.mtp.") {
            return nil
        }
        if name.hasPrefix("model.visual.") || name.hasPrefix("visual.")
            || name.hasPrefix("vision_tower.")
        {
            return nil
        }
        var name = name
        // Prefixes: HF `model.language_model.`, mlx-vlm `language_model.`.
        if name.hasPrefix("model.language_model.") {
            name = "model." + name.dropFirst("model.language_model.".count)
        } else if name.hasPrefix("language_model.") {
            name.removeFirst("language_model.".count)
        }
        // Rename the n-gram shards to `shards.{i}`, as mlx-vlm saves them.
        return name.replacing(/\.ngram_embedding\.shard_(\d+)\./) {
            ".ngram_embedding.shards.\($0.1)."
        }
    }

    private func ngramEmbedding(forKey key: String) throws -> Qwen4VLNGramEmbedding {
        let index = key.components(separatedBy: ".layers.").dropFirst().first?
            .split(separator: ".").first.flatMap { Int($0) }
        guard let index, model.layers.indices.contains(index),
            let ple = model.layers[index].ple
        else {
            throw ModelFactoryError.invalidConfiguration(
                "qwen4_exp: \(key) is not in a ple_layer_ids layer"
            )
        }
        return ple.pleEmbedding
    }

    private func checkNGramConstant(_ key: String, value: MLXArray) throws {
        let table = try ngramEmbedding(forKey: key)
        let rebuilt = table.rebuiltConstant(String(key.split(separator: ".").last!))!
        if !arrayEqual(rebuilt, value.asType(rebuilt.dtype)).item(Bool.self) {
            throw ModelFactoryError.invalidConfiguration(
                "qwen4_exp: \(key): the n-gram hash constants rebuilt from the config do not "
                    + "match the checkpoint (\(rebuilt.asArray(Int64.self)) vs "
                    + "\(value.asType(.int64).asArray(Int64.self))); check `seed` and the hash "
                    + "parameters"
            )
        }
    }

    /// Give the layers `destinations` the one quantization the layers `sources` share,
    /// in place of the sources' own settings.
    private static func moveQuantization(
        _ checkpoint: inout ModelCheckpoint,
        from sources: [String],
        to destinations: [String]
    ) throws {
        guard var settings = checkpoint.perLayerQuantization, let first = sources.first else {
            return
        }
        let quantization = settings.quantization(layer: first)
        guard sources.allSatisfy({ settings.quantization(layer: $0) == quantization }) else {
            throw ModelFactoryError.invalidConfiguration(
                "qwen4_exp: \(sources.joined(separator: ", ")) are stored as one layer "
                    + "but quantized differently"
            )
        }
        for source in sources {
            settings.perLayerQuantization[source] = nil
        }
        for destination in destinations {
            settings.perLayerQuantization[destination] = quantization.map { .quantize($0) } ?? .skip
        }
        checkpoint.perLayerQuantization = settings
    }

    /// Concatenate the layers `parts` into `target` along the output axis, with their
    /// scales and biases when quantized.
    private static func mergeLinears(
        _ weights: inout [String: MLXArray],
        _ parts: [String],
        target: String
    ) {
        for name in ["weight", "scales", "biases"] {
            let keys = parts.map { "\($0).\(name)" }
            if keys.allSatisfy({ weights[$0] != nil }) {
                weights["\(target).\(name)"] = concatenated(
                    keys.map { weights.removeValue(forKey: $0)! },
                    axis: -2
                )
            }
        }
    }

    /// Split a table stored as equal row shards into tables of `sizes` rows.
    private static func splitRows(_ shards: [MLXArray], sizes: [Int]) throws -> [MLXArray] {
        let rows = shards[0].dim(0)
        guard sizes.reduce(0, +) <= rows * shards.count else {
            throw ModelFactoryError.invalidConfiguration(
                "qwen4_exp: n-gram shards hold \(rows * shards.count) rows, need \(sizes.reduce(0, +))"
            )
        }
        var tables: [MLXArray] = []
        var start = 0
        for size in sizes {
            let end = start + size
            let first = start / rows
            let last = (end - 1) / rows
            let pieces = (first...last).map { i in
                shards[i][Swift.max(start - i * rows, 0)..<Swift.min(end - i * rows, rows)]
            }
            tables.append(concatenated(pieces))
            start = end
        }
        return tables
    }
}

// MARK: - LoRA

extension Qwen4VLModel: LoRAModel {
    public var loraLayers: [Module] {
        model.layers
    }
}

// MARK: - Chat conventions

// The checkpoint's template prompts Qwen3-Coder XML calls inside `<think>` turns.
// No hard-budget transition has been measured for this model.
extension Qwen4VLModel {
    public var toolCallFormat: ToolCallFormat? { .xmlFunction }
    public var reasoningConfig: ReasoningConfig? { QwenReasoningProtocol.tagged }
}

// MARK: - Vision tower (MLX-Minions, after mlx-lm PR #2141 `qwen4_exp/vision.py`)

private func qwen4VLRotate(_ x: MLXArray, cos: MLXArray, sin: MLXArray) -> MLXArray {
    let half = x.dim(-1) / 2
    let x = x.asType(.float32)
    return x * cos + concatenated([-x[.ellipsis, half...], x[.ellipsis, ..<half]], axis: -1) * sin
}

private final class Qwen4VLVisionAttention: Module {
    let heads: Int
    @ModuleInfo(key: "qkv") var qkv: Linear
    @ModuleInfo(key: "proj") var proj: Linear

    init(dimensions: Int, heads: Int) {
        self.heads = heads
        _qkv.wrappedValue = Linear(dimensions, 3 * dimensions, bias: true)
        _proj.wrappedValue = Linear(dimensions, dimensions, bias: true)
        super.init()
    }

    func callAsFunction(_ x: MLXArray, cos: MLXArray, sin: MLXArray) -> MLXArray {
        let count = x.dim(0)
        let width = x.dim(1)
        let parts = qkv(x).reshaped(count, 3, heads, -1).transposed(1, 0, 2, 3)
        let q = qwen4VLRotate(parts[0], cos: cos, sin: sin).asType(x.dtype)
        let k = qwen4VLRotate(parts[1], cos: cos, sin: sin).asType(x.dtype)
        let v = parts[2]
        let heads = [q, k, v].map { $0.transposed(1, 0, 2)[.newAxis] }
        let out = MLXFast.scaledDotProductAttention(
            queries: heads[0],
            keys: heads[1],
            values: heads[2],
            scale: pow(Float(q.dim(-1)), -0.5),
            mask: .none
        )
        return proj(out[0].transposed(1, 0, 2).reshaped(count, width))
    }
}

private final class Qwen4VLVisionMLP: Module, UnaryLayer {
    @ModuleInfo(key: "linear_fc1") var fc1: Linear
    @ModuleInfo(key: "linear_fc2") var fc2: Linear

    init(dimensions: Int, hidden: Int) {
        _fc1.wrappedValue = Linear(dimensions, hidden, bias: true)
        _fc2.wrappedValue = Linear(hidden, dimensions, bias: true)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        fc2(geluApproximate(fc1(x)))
    }
}

private final class Qwen4VLVisionBlock: Module {
    @ModuleInfo(key: "norm1") var norm1: LayerNorm
    @ModuleInfo(key: "norm2") var norm2: LayerNorm
    @ModuleInfo(key: "attn") var attn: Qwen4VLVisionAttention
    @ModuleInfo(key: "mlp") var mlp: Qwen4VLVisionMLP

    init(_ args: Qwen4VLVisionConfiguration) {
        _norm1.wrappedValue = LayerNorm(dimensions: args.hiddenSize, eps: 1e-6)
        _norm2.wrappedValue = LayerNorm(dimensions: args.hiddenSize, eps: 1e-6)
        _attn.wrappedValue = Qwen4VLVisionAttention(dimensions: args.hiddenSize, heads: args.numHeads)
        _mlp.wrappedValue = Qwen4VLVisionMLP(dimensions: args.hiddenSize, hidden: args.intermediateSize)
        super.init()
    }

    func callAsFunction(_ x: MLXArray, cos: MLXArray, sin: MLXArray) -> MLXArray {
        let x = x + attn(norm1(x), cos: cos, sin: sin)
        return x + mlp(norm2(x))
    }
}

private final class Qwen4VLPatchEmbed: Module {
    @ModuleInfo(key: "proj") var proj: Linear

    init(_ args: Qwen4VLVisionConfiguration) {
        let patch = args.inChannels * args.temporalPatchSize * args.patchSize * args.patchSize
        _proj.wrappedValue = Linear(patch, args.hiddenSize, bias: true)
        super.init()
    }
}

private final class Qwen4VLPatchMerger: Module {
    let dims: Int
    @ModuleInfo(key: "norm") var norm: LayerNorm
    @ModuleInfo(key: "linear_fc1") var fc1: Linear
    @ModuleInfo(key: "linear_fc2") var fc2: Linear

    init(_ args: Qwen4VLVisionConfiguration) {
        dims = args.hiddenSize * args.spatialMergeSize * args.spatialMergeSize
        _norm.wrappedValue = LayerNorm(dimensions: args.hiddenSize, eps: 1e-6)
        _fc1.wrappedValue = Linear(dims, dims, bias: true)
        _fc2.wrappedValue = Linear(dims, args.outHiddenSize, bias: true)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        fc2(gelu(fc1(norm(x).reshaped(-1, dims))))
    }
}

final class Qwen4VLVisionModel: Module {
    let merge: Int
    let side: Int
    // Plain floats: an MLXArray on a Module would be read as a checkpoint parameter.
    let invFreq: [Float]

    @ModuleInfo(key: "patch_embed") fileprivate var patchEmbed: Qwen4VLPatchEmbed
    @ModuleInfo(key: "pos_embed") var posEmbed: Embedding
    @ModuleInfo(key: "blocks") fileprivate var blocks: [Qwen4VLVisionBlock]
    @ModuleInfo(key: "merger") fileprivate var merger: Qwen4VLPatchMerger

    init(_ args: Qwen4VLVisionConfiguration) {
        merge = args.spatialMergeSize
        side = Int(Double(args.numPositionEmbeddings).squareRoot())
        let dims = args.hiddenSize / args.numHeads / 2
        invFreq = stride(from: 0, to: dims, by: 2).map {
            Float(pow(10_000.0, -Double($0) / Double(dims)))
        }
        _patchEmbed.wrappedValue = Qwen4VLPatchEmbed(args)
        _posEmbed.wrappedValue = Embedding(
            embeddingCount: args.numPositionEmbeddings,
            dimensions: args.hiddenSize
        )
        _blocks.wrappedValue = (0..<args.depth).map { _ in Qwen4VLVisionBlock(args) }
        _merger.wrappedValue = Qwen4VLPatchMerger(args)
        super.init()
    }

    /// One image's flattened patches `[gridH * gridW, C * T * P * P]`, in the HF processor's
    /// merge-block order, to one row per merged patch.
    func callAsFunction(_ patches: MLXArray, gridH gh: Int, gridW gw: Int) -> MLXArray {
        var h = patchEmbed.proj(patches.asType(patchEmbed.proj.weight.dtype))

        // Row and column of each patch, merge-block order.
        var rows = [Int]()
        var cols = [Int]()
        rows.reserveCapacity(gh * gw)
        cols.reserveCapacity(gh * gw)
        for bh in 0..<(gh / merge) {
            for bw in 0..<(gw / merge) {
                for mh in 0..<merge {
                    for mw in 0..<merge {
                        rows.append(bh * merge + mh)
                        cols.append(bw * merge + mw)
                    }
                }
            }
        }
        h = h + positionEmbedding(rows: rows, cols: cols, gh: gh, gw: gw).asType(h.dtype)

        let inv = MLXArray(invFreq)
        let r = MLXArray(rows.map(Float.init)).reshaped(-1, 1) * inv
        let c = MLXArray(cols.map(Float.init)).reshaped(-1, 1) * inv
        var freqs = concatenated([r, c], axis: -1)
        freqs = expandedDimensions(concatenated([freqs, freqs], axis: -1), axis: 1)
        let cos = MLX.cos(freqs)
        let sin = MLX.sin(freqs)
        for block in blocks {
            h = block(h, cos: cos, sin: sin)
        }
        return merger(h)
    }

    /// The learned grid resampled to (gh, gw), bilinear, corners aligned.
    private func positionEmbedding(rows: [Int], cols: [Int], gh: Int, gw: Int) -> MLXArray {
        func taps(_ i: Int, _ n: Int) -> (lo: Int, hi: Int, frac: Float) {
            let src = Double(i) * Double(side - 1) / Double(Swift.max(n - 1, 1))
            let lo = Int(src.rounded(.down))
            return (lo, Swift.min(lo + 1, side - 1), Float(src - Double(lo)))
        }
        var index = [Int32]()
        var weight = [Float]()
        index.reserveCapacity(rows.count * 4)
        weight.reserveCapacity(rows.count * 4)
        for (row, col) in zip(rows, cols) {
            let r = taps(row, gh)
            let c = taps(col, gw)
            for (ri, rw) in [(r.lo, 1 - r.frac), (r.hi, r.frac)] {
                for (ci, cw) in [(c.lo, 1 - c.frac), (c.hi, c.frac)] {
                    index.append(Int32(ri * side + ci))
                    weight.append(rw * cw)
                }
            }
        }
        let idx = MLXArray(index, [rows.count, 4])
        let w = MLXArray(weight, [rows.count, 4, 1])
        return (posEmbed(idx).asType(.float32) * w).sum(axis: 1)
    }
}
