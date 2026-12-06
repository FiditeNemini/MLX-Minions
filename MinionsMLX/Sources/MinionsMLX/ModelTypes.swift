import Foundation
import MLXLLM
import MLXLMCommon
import MLXScriptedLM
import MLXVLM

/// Model types MLX-Minions registers with mlx-swift-lm itself, for checkpoints whose
/// `model_type` the pinned library doesn't map yet (D-132). Registration is idempotent and runs
/// before every load, so nothing depends on launch order.
enum ModelTypes {
    static func register() async {
        // Qwen4-35B-A3B: the qwen4_exp architecture of Qwen3.8-Flash-Next (mlx-lm PR #2140).
        await LLMModelFactory.shared.typeRegistry.registerModelType("qwen4_moe") { data in
            let configuration = try JSONDecoder.json5().decode(
                Qwen4ExpConfiguration.self,
                from: data
            )
            return Qwen4MoeTextModel(wrapping: Qwen4ExpModel(configuration))
        }
        // With images: our Qwen4VLModel (MRoPE + vision tower, D-133), and Qwen3-VL's
        // processor, whose resize, normalisation and patch layout are Qwen4's.
        await VLMModelFactory.shared.typeRegistry.registerModelType("qwen4_moe") { data in
            Qwen4VLModel(try JSONDecoder.json5().decode(Qwen4VLConfiguration.self, from: data))
        }
        await VLMModelFactory.shared.processorRegistry.registerProcessorType("Qwen4VLProcessor") {
            data,
            tokenizer in
            Qwen3VLProcessor(
                try JSONDecoder.json5().decode(Qwen3VLProcessorConfiguration.self, from: data),
                tokenizer: tokenizer
            )
        }
    }
}

/// Qwen4 MoE, text only: `Qwen4ExpModel` with the checkpoint's vision tower left unread. The
/// MLX conversion stores it as `model.vision_tower.*`, a prefix the Flash-Next port doesn't
/// skip. Images go through the MLXVLM port instead.
final class Qwen4MoeTextModel: ForwardingLanguageModel, @unchecked Sendable {
    override var excludedCheckpointNamespaces: [String] {
        super.excludedCheckpointNamespaces + ["model.vision_tower"]
    }
}
