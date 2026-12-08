import Foundation
import MLX

// EXPERIMENTAL (D-140, 2026-12-07, user: "look at doing the looping this session, we'll treat
// it as experimental"). Recurrent depth for Qwen4-35B-A3B from the Looped-Qwen4-35B-A3B sidecar
// (sliderforthewin/Looped-Qwen4-35B-A3B, MIT). Math ported from jasontitus/loopedqwen-next (MIT):
// `src/looped_qwen_next/loop_math.py` (FourStreamWorkspaceEntry, GroupedCrossPassMixer,
// delta_rms_match) and `mlx_flash/looped_qwen38_flash.py` (pass order, per-pass caches,
// mixer_source "core_exit"). Notes: docs/dev/looped-qwen4.md.
//
// Layers 0..<coreStart run once, coreStart..<coreEnd run `passes` times, the rest once. Pass 0
// is the stock core; pass p ≥ 1 starts from the workspace entry (anchor = the prelude's output,
// state = the previous pass's core output) and mixes that previous output in before each mixer
// layer. Each pass keeps its own caches for the core layers.

/// The `mlx/default_tN` bundle: `loop_adapter_mlx.json` + `loop_adapter_mlx.safetensors`.
public final class Qwen4LoopAdapter: @unchecked Sendable {
    public struct Meta: Decodable, Sendable {
        public var format: String
        public var numPasses: Int
        public var coreStart: Int
        public var coreEnd: Int
        public var hcCount: Int
        public var hiddenSize: Int
        public var mixerLayers: [Int]
        public var mixerSource: String
        public var sHatMode: String
        public var deltaRmsMatch: Bool
        public var codaLoraLayers: Int
        public var loopCdOmega: Double

        enum CodingKeys: String, CodingKey {
            case format
            case numPasses = "num_passes"
            case coreStart = "core_start"
            case coreEnd = "core_end"
            case hcCount = "hc_count"
            case hiddenSize = "hidden_size"
            case mixerLayers = "mixer_layers"
            case mixerSource = "mixer_source"
            case sHatMode = "s_hat_mode"
            case deltaRmsMatch = "delta_rms_match"
            case codaLoraLayers = "coda_lora_layers"
            case loopCdOmega = "loop_cd_omega"
        }
    }

    public struct LoadError: LocalizedError {
        public var errorDescription: String?
        init(_ why: String) { errorDescription = "Loop adapter: \(why)" }
    }

    public let meta: Meta
    let weights: [String: MLXArray]

    /// The depth a bundle is folded for, read from its JSON alone (no weights).
    public static func passes(in folder: URL) throws -> Int {
        let json = folder.appending(path: "loop_adapter_mlx.json")
        return try JSONDecoder().decode(Meta.self, from: Data(contentsOf: json)).numPasses
    }
    static let eps: Float = 1e-6

    /// Reads and checks the bundle in `folder`. Only the variant this port implements is
    /// accepted: v4 delta_rms_match, rms_match state, core-exit mixers, no LoRA, no LoopCD.
    public init(folder: URL, hcCount: Int, hiddenSize: Int, layerCount: Int) throws {
        let json = folder.appending(path: "loop_adapter_mlx.json")
        let file = folder.appending(path: "loop_adapter_mlx.safetensors")
        let meta = try JSONDecoder().decode(Meta.self, from: Data(contentsOf: json))
        guard meta.format == "mlx_serve_looped_qwen4_exp_v1" else {
            throw LoadError("unknown format \(meta.format)")
        }
        guard meta.hcCount == hcCount, meta.hiddenSize == hiddenSize else {
            throw LoadError(
                "built for hc \(meta.hcCount) × \(meta.hiddenSize), model is \(hcCount) × \(hiddenSize)"
            )
        }
        guard 0 < meta.coreStart, meta.coreStart < meta.coreEnd, meta.coreEnd < layerCount else {
            throw LoadError("core \(meta.coreStart)..<\(meta.coreEnd) doesn't fit \(layerCount) layers")
        }
        guard (2...8).contains(meta.numPasses) else {
            throw LoadError("passes \(meta.numPasses) out of range")
        }
        guard meta.deltaRmsMatch, meta.sHatMode == "rms_match", meta.mixerSource == "core_exit",
            meta.codaLoraLayers == 0, meta.loopCdOmega == 0
        else {
            throw LoadError("only the v4 rms_match / core_exit / no-LoRA / no-LoopCD bundle is supported")
        }
        guard meta.mixerLayers.allSatisfy({ (meta.coreStart..<meta.coreEnd).contains($0) }) else {
            throw LoadError("mixer layers outside the core")
        }
        let raw = try loadArrays(url: file)
        var w: [String: MLXArray] = [:]
        // Everything in float32: the projections are rank 128, so this costs ~100 MB at most.
        for (k, v) in raw { w[k] = v.asType(.float32) }
        var needed = [
            "workspace_entry.entry_a_t", "workspace_entry.entry_b_t",
            "workspace_entry.norm_a.weight", "workspace_entry.norm_s.weight",
        ]
        for lid in meta.mixerLayers {
            needed += ["mixer.\(lid).mix_a_t", "mixer.\(lid).mix_b_t", "mixer.\(lid).norm.weight"]
        }
        for p in 1..<meta.numPasses {
            needed += ["pass.\(p).workspace_entry.gs_tanh", "pass.\(p).workspace_entry.gm_tanh"]
            for lid in meta.mixerLayers {
                needed += [
                    "pass.\(p).mixer.\(lid).gamma_tanh", "pass.\(p).mixer.\(lid).one_plus_dkappa_tanh",
                ]
            }
        }
        if let missing = needed.first(where: { w[$0] == nil }) {
            throw LoadError("missing tensor \(missing)")
        }
        // GroupedRMSNorm uses (1 + weight).
        for k in w.keys
        where k.hasSuffix("norm.weight") || k.hasSuffix("norm_a.weight") || k.hasSuffix("norm_s.weight") {
            w[k] = w[k]! + 1
        }
        self.meta = meta
        self.weights = w
    }

    var core: Range<Int> { meta.coreStart..<meta.coreEnd }

    private func streams(_ x: MLXArray) -> MLXArray {
        x.reshaped(Array(x.shape.dropLast()) + [meta.hcCount, meta.hiddenSize]).asType(.float32)
    }

    private func rms(_ x: MLXArray) -> MLXArray {
        sqrt(mean(x * x, axis: -1, keepDims: true) + Self.eps)
    }

    /// `src` scaled per stream to `ref`'s RMS.
    private func rmsMatch(_ src: MLXArray, _ ref: MLXArray) -> MLXArray {
        src * (rms(ref) / rms(src))
    }

    private func norm(_ x4: MLXArray, _ key: String) -> MLXArray {
        x4 * rsqrt(mean(x4 * x4, axis: -1, keepDims: true) + Self.eps) * weights[key]!
    }

    private func flat(_ x4: MLXArray) -> MLXArray {
        x4.reshaped(Array(x4.shape.dropLast(2)) + [meta.hcCount * meta.hiddenSize])
    }

    /// The core's input for pass `p` ≥ 1.
    func entry(anchor: MLXArray, state: MLXArray, pass p: Int) -> MLXArray {
        let af = streams(anchor)
        let ns = norm(streams(state), "workspace_entry.norm_s.weight")
        let na = norm(af, "workspace_entry.norm_a.weight")
        let sHat = rmsMatch(ns, af)
        let cat = concatenated([flat(ns), flat(na)], axis: -1)
        let delta = matmul(
            matmul(cat, weights["workspace_entry.entry_a_t"]!),
            weights["workspace_entry.entry_b_t"]!
        ).reshaped(af.shape)
        let gs = weights["pass.\(p).workspace_entry.gs_tanh"]!
        let gm = weights["pass.\(p).workspace_entry.gm_tanh"]!
        let out = af + gs * (sHat - af) + gm * rmsMatch(delta, af)
        return flat(out).asType(anchor.dtype)
    }

    /// `x` (the input to mixer layer `layer`) with the previous pass's core output mixed in.
    func mix(_ x: MLXArray, previous: MLXArray, layer lid: Int, pass p: Int) -> MLXArray {
        guard meta.mixerLayers.contains(lid) else { return x }
        let u = norm(streams(previous), "mixer.\(lid).norm.weight")
        let xf = streams(x)
        let delta = matmul(
            matmul(flat(u), weights["mixer.\(lid).mix_a_t"]!),
            weights["mixer.\(lid).mix_b_t"]!
        ).reshaped(xf.shape)
        let onePlus = weights["pass.\(p).mixer.\(lid).one_plus_dkappa_tanh"]!
        let gamma = weights["pass.\(p).mixer.\(lid).gamma_tanh"]!
        return flat(onePlus * xf + gamma * rmsMatch(delta, xf)).asType(x.dtype)
    }
}
