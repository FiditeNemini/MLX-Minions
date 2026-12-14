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
        // D-038 (trial/batching): Qwen4 always loads through our own forward (MLXVLM,
        // `Qwen4VLModel`), which batches; no text-only loader, so the library falls back to MLXVLM.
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
