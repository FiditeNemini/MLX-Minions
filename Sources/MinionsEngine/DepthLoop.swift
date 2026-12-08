import Foundation

/// D-141 (experimental, from D-140): an optional recurrent-depth loop per model. Off by default.
/// The Looped-Qwen4 sidecar runs Qwen4's middle layers 2 or 3 times per token; each depth has its
/// own bundle (`loop_adapter_mlx.json` + `.safetensors`), found in the model's
/// `loops/default_t<N>` folder. A depth is offered only when its bundle is there.
public enum DepthLoop {
    /// The depths a sidecar can be folded for; 1 pass is the stock model ("Off").
    public static let depths = [2, 3]
    public static let folderName = "loops"

    /// A loop to apply when the model loads.
    public struct Choice: Sendable, Equatable {
        public var folder: URL
        public var passes: Int
        public init(folder: URL, passes: Int) {
            self.folder = folder
            self.passes = passes
        }
    }

    /// Model types the sidecar is built for (Looped-Qwen4-35B-A3B targets `qwen4_moe`).
    public static let modelTypes: Set<String> = ["qwen4_moe"]

    /// Whether `model` can take a depth loop: its `config.json` names a supported model type.
    public static func supports(model: URL) -> Bool {
        guard let data = try? Data(contentsOf: model.appending(path: "config.json")),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        let text = object["text_config"] as? [String: Any]
        let type = (object["model_type"] as? String) ?? (text?["model_type"] as? String)
        return type.map(modelTypes.contains) ?? false
    }

    /// The bundle for `passes` in `model`, if it is complete and declares that depth.
    public static func bundle(in model: URL, passes: Int) -> URL? {
        guard depths.contains(passes) else { return nil }
        let folder = model.appending(path: "\(folderName)/default_t\(passes)", directoryHint: .isDirectory)
        let json = folder.appending(path: "loop_adapter_mlx.json")
        let weights = folder.appending(path: "loop_adapter_mlx.safetensors")
        guard FileManager.default.fileExists(atPath: weights.path),
            let data = try? Data(contentsOf: json),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            (object["num_passes"] as? Int) == passes
        else { return nil }
        return folder
    }

    /// The depths `model` can run, in order.
    public static func availablePasses(in model: URL) -> [Int] {
        depths.filter { bundle(in: model, passes: $0) != nil }
    }

    /// Stored choices kept: 2 or 3 passes; anything else means off.
    public static func sanitized(_ choices: [String: Int]) -> [String: Int] {
        choices.filter { depths.contains($0.value) }
    }

    /// What to apply when `model` loads: nil when off, or when the chosen bundle is missing.
    public static func resolve(model: URL, chosen: Int?) -> Choice? {
        guard let chosen, let folder = bundle(in: model, passes: chosen) else { return nil }
        return Choice(folder: folder, passes: chosen)
    }
}
