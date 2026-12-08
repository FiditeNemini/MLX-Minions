import Foundation
import MLX
import MLXLMCommon
import MLXVLM

/// D-140 (experimental): compare stock Qwen4 with the recurrent-depth sidecar on one model load.
/// For each depth: next-token NLL over a text (lower is better; the card's own held-out gain at
/// T=3 is ~0.0075 nats), then a greedy answer with its decode speed.
public enum LoopCheck {
    public struct Row: Sendable {
        public var passes: Int
        public var nll: Double
        public var tokens: Int
        public var answer: String
        public var answerTokens: Int
        public var tokensPerSecond: Double
    }

    public static func run(
        model folder: URL,
        loop loopFolder: URL,
        text: String,
        prompt: String,
        maxTokens: Int,
        log: @Sendable (String) -> Void
    ) async throws -> [Row] {
        await ModelTypes.register()
        log("loading \(folder.lastPathComponent) (MLXVLM: our Qwen4VL forward)…")
        let container = try await VLMModelFactory.shared.loadContainer(
            from: folder,
            using: CompatTokenizerLoader()
        )
        let adapter: Qwen4LoopAdapter = try await container.perform { context in
            guard let model = context.model as? Qwen4VLModel else {
                throw Qwen4LoopAdapter.LoadError(
                    "\(folder.lastPathComponent) isn't a Qwen4 (qwen4_moe) model"
                )
            }
            let shape = model.loopShape
            return try Qwen4LoopAdapter(
                folder: loopFolder,
                hcCount: shape.hcCount,
                hiddenSize: shape.hiddenSize,
                layerCount: shape.layers
            )
        }
        log(
            "loop: core \(adapter.meta.coreStart)..<\(adapter.meta.coreEnd), \(adapter.meta.numPasses) passes, mixers \(adapter.meta.mixerLayers)"
        )
        var rows: [Row] = []
        for passes in [1, adapter.meta.numPasses] {
            let (nll, count) = try await container.perform { context in
                let model = context.model as! Qwen4VLModel
                try model.setLoop(passes > 1 ? adapter : nil, passes: passes)
                let ids = context.tokenizer.encode(text: text)
                let input = MLXArray(ids.map(Int32.init)).reshaped(1, -1)
                let cache = try model.newCache(parameters: nil)
                let logits = model(input[0..., ..<(ids.count - 1)], cache: cache).asType(.float32)
                let targets = input[0..., 1...]
                let logProbs = logits - logSumExp(logits, axis: -1, keepDims: true)
                let picked = takeAlong(logProbs, targets.expandedDimensions(axis: -1), axis: -1)
                let value = -mean(picked).item(Float.self)
                return (Double(value), ids.count - 1)
            }
            log(String(format: "T=%d: NLL %.5f over %d tokens", passes, nll, count))
            let input = UserInput(chat: [.user(prompt)], additionalContext: ["enable_thinking": false])
            let prepared = try await container.prepare(input: input)
            let parameters = GenerateParameters(maxTokens: maxTokens, temperature: 0)
            var answer = ""
            var info: GenerateCompletionInfo?
            for await piece in try await container.generate(input: prepared, parameters: parameters) {
                switch piece {
                case .chunk(let c): answer += c
                case .info(let i): info = i
                default: break
                }
            }
            rows.append(
                Row(
                    passes: passes,
                    nll: nll,
                    tokens: count,
                    answer: answer.trimmingCharacters(in: .whitespacesAndNewlines),
                    answerTokens: info?.generationTokenCount ?? 0,
                    tokensPerSecond: info?.tokensPerSecond ?? 0
                )
            )
            log(
                String(
                    format: "T=%d: %d tokens at %.1f tok/s",
                    passes,
                    rows.last!.answerTokens,
                    rows.last!.tokensPerSecond
                )
            )
        }
        return rows
    }
}
