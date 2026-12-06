import Foundation
import MinionsCore
import MinionsEngine

/// D-128: the models the reader can diagnose with. D-137: MLX models in MLX-Minions' models
/// folder run in the reader itself (its app target links MinionsMLX; this core stays MLX-free and
/// only finds them), Qwen4 first, then Inkling 2. Endpoints stay as options, on this Mac or the
/// local network only (`EndpointAddress`): external engines (shared models folder) and servers
/// found running here (LM Studio, Ollama, llama-server, oMLX).
public struct DiagnosisModelChoice: Hashable, Codable, Sendable, Identifiable {
    public var id: String { endpoint.absoluteString + "|" + model }
    public var model: String
    /// Where it comes from, for the picker ("External engine", "LM Studio").
    public var source: String
    public var endpoint: URL
    public var flavour: ExternalEngineSpec.Flavour
    public var contextWindow: Int?
    /// D-137: an MLX model folder, loaded in this process (the app builds the chat model).
    public var mlxFolder: String?

    public init(
        model: String,
        source: String,
        endpoint: URL,
        flavour: ExternalEngineSpec.Flavour = .openAI,
        contextWindow: Int? = nil,
        mlxFolder: String? = nil
    ) {
        self.model = model
        self.source = source
        self.endpoint = endpoint
        self.flavour = flavour
        self.contextWindow = contextWindow
        self.mlxFolder = mlxFolder
    }

    /// An MLX choice has no endpoint: the app loads it in process.
    public struct NeedsLocalModel: Error {}

    /// The endpoint's chat model; MLX choices throw `NeedsLocalModel`.
    public func chatModel() throws -> any ChatModel {
        if mlxFolder != nil { throw NeedsLocalModel() }
        return switch flavour {
        case .openAI:
            try OpenAIEndpointModel(endpoint: endpoint.absoluteString, model: model, localNetwork: true)
        case .anthropic:
            AnthropicMessagesModel(endpoint: endpoint, model: model)
        }
    }
}

public enum DiagnosisModels {
    /// Servers looked for on this Mac, at their usual ports.
    public static let knownServers: [(name: String, address: String)] = [
        ("LM Studio", "127.0.0.1:1234"),
        ("Ollama", "127.0.0.1:11434"),
        ("llama-server", "127.0.0.1:8080"),
        ("oMLX", "127.0.0.1:8000"),
    ]

    /// MLX-Minions' models folder (shared by its builds): `MINIONS_MODELS` or Application Support.
    public static func modelsRoot(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL
    {
        if let path = environment["MINIONS_MODELS"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return URL.applicationSupportDirectory.appendingPathComponent("MLX-Minions/Models", isDirectory: true)
    }

    /// The models folder's entries the reader can use: external engines, and MLX models (D-137)
    /// ranked Qwen4, Inkling 2, then the rest by name. GGUF models aren't offered.
    public static func installed(in root: URL) -> (
        engines: [DiagnosisModelChoice], mlx: [DiagnosisModelChoice]
    ) {
        let folders =
            (try? FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []
        var engines: [DiagnosisModelChoice] = []
        var mlx: [(rank: Int, choice: DiagnosisModelChoice)] = []
        for folder in folders.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                continue
            }
            if let spec = ExternalEngineSpec.read(folder: folder),
                EndpointAddress.normalize(spec.address) != nil
            {
                engines.append(
                    DiagnosisModelChoice(
                        model: spec.model,
                        source: "External engine \u{201C}\(folder.lastPathComponent)\u{201D}",
                        endpoint: spec.endpoint,
                        flavour: spec.flavour,
                        contextWindow: spec.contextWindow
                    )
                )
            } else if let type = mlxModelType(in: folder) {
                mlx.append(
                    (
                        rank(modelType: type),
                        DiagnosisModelChoice(
                            model: folder.lastPathComponent,
                            source: mlxSource,
                            endpoint: URL(fileURLWithPath: folder.path),
                            contextWindow: mlxContext,
                            mlxFolder: folder.path
                        )
                    )
                )
            }
        }
        let ranked = mlx.enumerated().sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }
        return (engines, ranked.map(\.element.choice))
    }

    public static let mlxSource = "MLX in this app"
    /// Room for the briefing, tool results and the report; well inside Qwen4's and Inkling's own.
    static let mlxContext = 65_536

    /// Qwen4 first, then Inkling 2 (the team's models, D-132), then the rest.
    static func rank(modelType: String) -> Int {
        switch modelType {
        case "qwen4_moe": 0
        case "inkling2", "inkling2_loop": 1
        default: 2
        }
    }

    /// The `model_type` of a folder holding an MLX model (config.json and safetensors weights).
    static func mlxModelType(in folder: URL) -> String? {
        let files =
            (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        guard files.contains(where: { $0.pathExtension == "safetensors" }),
            let data = try? Data(contentsOf: folder.appendingPathComponent("config.json")),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object["model_type"] as? String ?? "unknown"
    }

    /// Asks each known server (and `extra` addresses) for its models, briefly; silent ones are skipped.
    public static func discover(extra: [String] = [], timeout: TimeInterval = 1.5) async
        -> [DiagnosisModelChoice]
    {
        let targets = knownServers + extra.map { ("Server at \($0)", $0) }
        return await withTaskGroup(of: [DiagnosisModelChoice].self) { group in
            for (name, address) in targets {
                guard let endpoint = EndpointAddress.normalize(address) else { continue }
                group.addTask {
                    var request = URLRequest(
                        url: endpoint.appendingPathComponent("models"),
                        timeoutInterval: timeout
                    )
                    request.cachePolicy = .reloadIgnoringLocalCacheData
                    guard let (data, response) = try? await URLSession.shared.data(for: request),
                        (response as? HTTPURLResponse)?.statusCode == 200
                    else { return [] }
                    let place = endpoint.host().map { $0 + (endpoint.port.map { ":\($0)" } ?? "") } ?? address
                    return EndpointModelList.parse(data).filter { !isEmbedding($0) }.map {
                        DiagnosisModelChoice(model: $0, source: "\(name) (\(place))", endpoint: endpoint)
                    }
                }
            }
            var all: [DiagnosisModelChoice] = []
            for await found in group { all += found }
            return all.sorted { ($0.source, $0.model) < ($1.source, $1.model) }
        }
    }

    /// Embedding models can't hold a conversation; servers list them beside chat models.
    static func isEmbedding(_ id: String) -> Bool {
        let lower = id.lowercased()
        return lower.contains("embed") || lower.contains("rerank")
    }
}
