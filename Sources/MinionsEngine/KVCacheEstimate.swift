import Foundation

/// D-084: how big a model's prompt cache must be to keep a whole conversation at its context
/// limit. A kept conversation is its KV cache: per token, each full-attention layer stores a key
/// and a value per KV head. Linear-attention layers (Qwen3.5) keep a fixed state and sliding-window
/// layers stop growing at their window, so neither counts.
public enum KVCacheEstimate {
    public static func bytesPerToken(config data: Data) -> Int? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
            let top = object as? [String: Any]
        else { return nil }
        let config = (top["text_config"] as? [String: Any]) ?? top
        func int(_ key: String) -> Int? {
            guard let n = config[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                let v = Int(exactly: n.doubleValue), v > 0
            else { return nil }
            return v
        }
        guard let layers = int("num_hidden_layers"), let heads = int("num_attention_heads") else {
            return nil
        }
        let kvHeads = int("num_key_value_heads") ?? heads
        guard let headDim = int("head_dim") ?? int("hidden_size").map({ $0 / heads }), headDim > 0 else {
            return nil
        }
        var full = layers
        if let types = config["layer_types"] as? [String], !types.isEmpty {
            full = types.filter { $0 == "full_attention" }.count
        }
        let dtype =
            (config["dtype"] as? String) ?? (config["torch_dtype"] as? String)
            ?? (top["torch_dtype"] as? String)
        let width = dtype == "float32" ? 4 : 2
        return full * 2 * kvHeads * headDim * width
    }

    /// The prompt cache for one model: the user's setting, raised to hold one conversation at
    /// the model's context limit plus a quarter more (agents' instructions, another task). Off
    /// (0) stays off; an unknown shape or window keeps the setting.
    public static func budget(setting: Int, bytesPerToken: Int?, contextTokens: Int?) -> Int {
        guard setting > 0, let bytesPerToken, let contextTokens, contextTokens > 0 else {
            return max(0, setting)
        }
        let (conversation, overflow) = bytesPerToken.multipliedReportingOverflow(by: contextTokens)
        guard !overflow else { return setting }
        return max(setting, conversation / 4 * 5)
    }
}
