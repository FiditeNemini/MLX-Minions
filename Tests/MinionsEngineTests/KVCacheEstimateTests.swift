import Foundation
import MinionsEngine
import Testing

// D-084: a model's prompt cache grows with its context limit, sized from its attention shape.

@Suite struct KVCacheEstimateTests {
    /// Ornith-1.5-9B / Qwen3.5-4B: 8 of 32 layers full attention, 4 KV heads of 256, bf16.
    static let qwen35 = #"""
        {"model_type":"qwen3_5","text_config":{"num_hidden_layers":32,"num_key_value_heads":4,
        "head_dim":256,"num_attention_heads":16,"hidden_size":4096,"dtype":"bfloat16",
        "layer_types":["linear_attention","linear_attention","linear_attention","full_attention",
        "linear_attention","linear_attention","linear_attention","full_attention",
        "linear_attention","linear_attention","linear_attention","full_attention",
        "linear_attention","linear_attention","linear_attention","full_attention",
        "linear_attention","linear_attention","linear_attention","full_attention",
        "linear_attention","linear_attention","linear_attention","full_attention",
        "linear_attention","linear_attention","linear_attention","full_attention",
        "linear_attention","linear_attention","linear_attention","full_attention"]}}
        """#

    @Test func qwen35HybridIs32KBAToken() {
        #expect(KVCacheEstimate.bytesPerToken(config: Data(Self.qwen35.utf8)) == 8 * 2 * 4 * 256 * 2)
    }

    @Test func plainModelsCountEveryLayerAndDeriveHeadDim() {
        let llama =
            #"{"num_hidden_layers":16,"num_attention_heads":32,"num_key_value_heads":8,"hidden_size":2048,"torch_dtype":"float16"}"#
        #expect(KVCacheEstimate.bytesPerToken(config: Data(llama.utf8)) == 16 * 2 * 8 * 64 * 2)
        let float32 =
            #"{"num_hidden_layers":2,"num_attention_heads":4,"hidden_size":256,"torch_dtype":"float32"}"#
        #expect(KVCacheEstimate.bytesPerToken(config: Data(float32.utf8)) == 2 * 2 * 4 * 64 * 4)
    }

    @Test func slidingWindowLayersDontGrow() {
        let gemma =
            #"{"num_hidden_layers":4,"num_attention_heads":8,"num_key_value_heads":2,"head_dim":128,"layer_types":["sliding_attention","sliding_attention","sliding_attention","full_attention"]}"#
        #expect(KVCacheEstimate.bytesPerToken(config: Data(gemma.utf8)) == 1 * 2 * 2 * 128 * 2)
    }

    @Test func unknownShapesGiveNil() {
        #expect(KVCacheEstimate.bytesPerToken(config: Data("{}".utf8)) == nil)
        #expect(KVCacheEstimate.bytesPerToken(config: Data("nope".utf8)) == nil)
        #expect(
            KVCacheEstimate.bytesPerToken(
                config: Data(#"{"num_hidden_layers":-3,"num_attention_heads":4,"hidden_size":64}"#.utf8)
            ) == nil
        )
    }

    @Test func theBudgetHoldsAFullConversationAndAQuarterMore() {
        let perToken = 32_768
        // 9B at 256K: 8 GiB for the conversation, 10 GiB with room for prefixes.
        #expect(
            KVCacheEstimate.budget(setting: 2 << 30, bytesPerToken: perToken, contextTokens: 262_144) == 10
                << 30
        )
        // A small limit needs less than the setting: the setting stands.
        #expect(
            KVCacheEstimate.budget(setting: 2 << 30, bytesPerToken: perToken, contextTokens: 32_768) == 2
                << 30
        )
        // Off stays off; an unknown shape or window keeps the setting.
        #expect(KVCacheEstimate.budget(setting: 0, bytesPerToken: perToken, contextTokens: 262_144) == 0)
        #expect(
            KVCacheEstimate.budget(setting: 2 << 30, bytesPerToken: nil, contextTokens: 262_144) == 2 << 30
        )
        #expect(
            KVCacheEstimate.budget(setting: 2 << 30, bytesPerToken: perToken, contextTokens: nil) == 2 << 30
        )
    }
}
