import Foundation
import MinionsCore
import MinionsEngine

/// D-128: the models the reader can diagnose with. The reader stays MLX-free (D-121), so it talks
/// to models over the OpenAI or Anthropic style, on this Mac or the local network only
/// (`EndpointAddress`): MLX-Minions' external engines (shared models folder) and servers it finds
/// running here (LM Studio, Ollama, llama-server, oMLX). MLX and GGUF models in the models folder
/// run inside MLX-Minions only; the picker lists them so it's clear why they can't be chosen.
public struct DiagnosisModelChoice: Hashable, Codable, Sendable, Identifiable {
    public var id: String { endpoint.absoluteString + "|" + model }
    public var model: String
    /// Where it comes from, for the picker ("External engine", "LM Studio").
    public var source: String
    public var endpoint: URL
    public var flavour: ExternalEngineSpec.Flavour
    public var contextWindow: Int?
    /// D-131: a GGUF model in MLX-Minions' models folder (the first shard). The reader serves it
    /// with MLX-Minions' bundled llama-server on 127.0.0.1 when a diagnosis starts.
    public var ggufFile: String?

    public init(
        model: String,
        source: String,
        endpoint: URL,
        flavour: ExternalEngineSpec.Flavour = .openAI,
        contextWindow: Int? = nil,
        ggufFile: String? = nil
    ) {
        self.model = model
        self.source = source
        self.endpoint = endpoint
        self.flavour = flavour
        self.contextWindow = contextWindow
        self.ggufFile = ggufFile
    }

    public func chatModel() throws -> any ChatModel {
        switch flavour {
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

    /// The models folder's entries the reader can use: external engines, and GGUF models (served
    /// by the bundled llama-server, D-131). MLX models run only inside MLX-Minions and are left out.
    public static func installed(in root: URL) -> (
        engines: [DiagnosisModelChoice], gguf: [DiagnosisModelChoice]
    ) {
        let folders =
            (try? FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []
        var engines: [DiagnosisModelChoice] = []
        var gguf: [DiagnosisModelChoice] = []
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
            } else if let file = ggufFile(in: folder) {
                gguf.append(
                    DiagnosisModelChoice(
                        model: folder.lastPathComponent,
                        source: "GGUF in MLX-Minions",
                        endpoint: URL(string: "http://127.0.0.1/v1")!,
                        ggufFile: file.path
                    )
                )
            }
        }
        return (engines, gguf)
    }

    /// The model file to load: a single .gguf, or the first shard ("-00001-of-"); never the
    /// vision projector (mmproj).
    static func ggufFile(in folder: URL) -> URL? {
        let files =
            (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let models = files.filter {
            $0.pathExtension.lowercased() == "gguf" && !$0.lastPathComponent.lowercased().contains("mmproj")
        }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
        return models.first { $0.lastPathComponent.contains("-00001-of-") } ?? models.first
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
