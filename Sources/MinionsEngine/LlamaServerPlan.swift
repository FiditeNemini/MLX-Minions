import Foundation

/// llama-engine (D-039): GGUF models run on the app's own `llama-server` (llama.cpp, built from a
/// pinned tag by `Scripts/build-llama-server.sh`). Pure rules: which model folders are GGUF, and
/// how a server is started for one. The process itself lives in MinionsMLX (`LlamaServerModel`).
public enum LlamaServerPlan {
    /// A GGUF model folder's files: the model (first part when split) and an optional vision
    /// projector (`mmproj*.gguf`), used for image input.
    public struct Files: Equatable, Sendable {
        public var model: URL
        public var projector: URL?
    }

    /// Nil unless `folder` holds exactly one GGUF model (a split model counts once) and is not an
    /// MLX folder (no `config.json`).
    public static func files(in folder: URL) -> Files? {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: folder.appendingPathComponent("config.json").path),
            let names = try? fm.contentsOfDirectory(atPath: folder.path)
        else { return nil }
        let ggufs = names.filter { $0.lowercased().hasSuffix(".gguf") && !$0.hasPrefix(".") }.sorted()
        // "mmproj-…" or "<model>-mmproj-…": a model file never has "mmproj" in its name.
        let projectors = ggufs.filter { $0.lowercased().contains("mmproj") }
        let parts = ggufs.filter { !$0.lowercased().contains("mmproj") }
        // A split model is "<name>-00001-of-0000N.gguf", "<name>-00002-of-…": one model.
        let models = parts.filter { !isLaterPart($0) }
        guard models.count == 1, let model = models.first, projectors.count <= 1 else { return nil }
        return Files(
            model: folder.appendingPathComponent(model),
            projector: projectors.first.map { folder.appendingPathComponent($0) }
        )
    }

    private static func isLaterPart(_ name: String) -> Bool {
        guard
            let range = name.range(
                of: #"-(\d{5})-of-\d{5}\.gguf$"#,
                options: [.regularExpression, .caseInsensitive]
            )
        else { return false }
        return !name[range].hasPrefix("-00001-")
    }

    /// Bytes of every `.gguf` file: about what the model takes once loaded.
    public static func weightBytes(_ folder: URL) -> Int64 {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return 0 }
        return names.filter { $0.lowercased().hasSuffix(".gguf") }.reduce(Int64(0)) { total, name in
            let size =
                (try? fm.attributesOfItem(atPath: folder.appendingPathComponent(name).path)[.size]) as? Int64
            return total + (size ?? 0)
        }
    }

    /// Context per generation slot; llama-server shares `--ctx-size` across `--parallel` slots.
    public static let defaultContextPerSlot = 16384

    /// Loopback only, all layers on the GPU, the model's own chat template (`--jinja`, which also
    /// gives OpenAI tool calls), reasoning split out as `reasoning_content`, no web page.
    public static func arguments(
        model: URL,
        projector: URL?,
        port: Int,
        parallel: Int,
        contextPerSlot: Int = defaultContextPerSlot
    ) -> [String] {
        let slots = max(1, parallel)
        var args = [
            "--model", model.path,
            "--host", "127.0.0.1",
            "--port", String(port),
            "--parallel", String(slots),
            "--ctx-size", String(slots * max(1024, contextPerSlot)),
            "--n-gpu-layers", "999",
            "--jinja",
            "--reasoning-format", "deepseek",
            "--no-webui",
        ]
        if let projector { args += ["--mmproj", projector.path] }
        return args
    }

    /// The server's whole environment: its per-launch key (`LLAMA_API_KEY`) and nothing of the
    /// app's own environment.
    public static func environment(apiKey: String) -> [String: String] {
        ["LLAMA_API_KEY": apiKey, "PATH": "/usr/bin:/bin"]
    }
}
