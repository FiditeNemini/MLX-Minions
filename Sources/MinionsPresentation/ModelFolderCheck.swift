import Foundation

/// Settings ▸ Models ▸ Add Model… (UAT 23 Nov): whether a folder the user picked looks like an MLX
/// model, or a GGUF model for llama-server (D-039), before it is copied into the models folder.
/// Names only; nothing is read or run.
public enum ModelFolderCheck {
    /// Nil when the folder can be added, else why not (for the user).
    public static func problem(files: [String], name: String, existing: [String]) -> String? {
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), name.count <= 200 else {
            return "That folder name can't be used for a model."
        }
        let lower = Set(files.map { $0.lowercased() })
        if existing.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            return "A model named “\(name)” is already installed."
        }
        let ggufs = lower.filter { $0.hasSuffix(".gguf") }
        if !lower.contains("config.json"), !ggufs.isEmpty {
            // D-039: one model file (a split model's parts count once), plus an optional
            // mmproj vision projector.
            let models = ggufs.filter {
                !$0.contains("mmproj")
                    && ($0.range(of: #"-\d{5}-of-\d{5}\.gguf$"#, options: .regularExpression) == nil
                        || $0.contains("-00001-of-"))
            }
            guard models.count == 1 else {
                return models.isEmpty
                    ? "It has only a vision projector (mmproj), no GGUF model file."
                    : "It has \(models.count) GGUF model files; keep one model per folder."
            }
            guard ggufs.filter({ $0.contains("mmproj") }).count <= 1 else {
                return "It has more than one vision projector (mmproj); keep one."
            }
            return nil
        }
        guard lower.contains("config.json") else {
            return "It has no config.json or .gguf file, so it isn't a model folder."
        }
        guard lower.contains(where: { $0.hasSuffix(".safetensors") }) else {
            return
                "It has no .safetensors weights, so it isn't an MLX model folder."
        }
        guard lower.contains("tokenizer.json") || lower.contains("tokenizer_config.json") else {
            return "It has no tokenizer (tokenizer.json or tokenizer_config.json)."
        }
        return nil
    }
}
