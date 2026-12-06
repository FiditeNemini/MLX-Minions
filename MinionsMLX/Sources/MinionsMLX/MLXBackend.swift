import Foundation
import MLX
import MinionsContainer
import MinionsCore
import MinionsEngine
import MinionsWeb
import os

let log = Logger(subsystem: "com.willdee.minions", category: "mlx")

/// The production backend: in-process MLX model, Apple Container sandboxes, WebKit fetcher.
public struct MLXBackend: EngineBackend {
    /// Every model in the models folder (RT-007); each task runs on its agent's model or the
    /// default, loaded on first use.
    public let library: MLXModelLibrary
    /// One WebKit fetcher (and so one egress proxy) per backend.
    public let webFetcher: WebKitFetcher
    /// The app's own SearXNG, one per backend, used when that search is chosen (D-033).
    public let managedSearXNG = ManagedSearXNG()
    /// The app-managed exit container (D-054): WireGuard, Tor or both; ready once each carries
    /// traffic (a lookup through the VPN, a Tor circuit).
    public let exit = ExitService { socks, isTor in
        isTor ? await EgressProxy.probeTor(socks) : await EgressProxy.probe(socks)
    }

    /// `search`: who answers `web_search` (D-031; DuckDuckGo unless the user configured their
    /// own SearXNG).
    public init(modelsRoot: URL, defaultModel: String?, search: SearchChoice = .duckDuckGo) {
        self.library = MLXModelLibrary(root: modelsRoot, defaultID: defaultModel)
        self.webFetcher = WebKitFetcher(search: search)
    }

    /// One model folder as the default; its siblings are available too.
    public init(modelDirectory: URL, search: SearchChoice = .duckDuckGo) {
        self.init(
            modelsRoot: modelDirectory.deletingLastPathComponent(),
            defaultModel: modelDirectory.lastPathComponent,
            search: search
        )
    }

    /// Changes who answers `web_search` (Settings): nil for DuckDuckGo, `managed` for the app's
    /// own SearXNG, or the address of the user's (as `--searxng`). A bad address throws and
    /// leaves the choice as it was.
    public func setSearch(searxng: String?) async throws(WebError) {
        var choice = try SearchChoice.parse(searxng: searxng)
        if case .managedSearXNG = choice { choice = .managedSearXNG(managedSearXNG) }
        await webFetcher.setSearch(choice)
    }

    public var name: String { "mlx" }
    public var model: any ChatModel { library }
    public var models: any ModelCatalog { library }
    public var sandbox: any SandboxRuntime { AppleContainerSandbox() }
    public var web: any WebFetching { webFetcher }

    /// The first model folder under `root` that has a config.json, if any.
    public static func installedModel(in root: URL) -> URL? {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
            return nil
        }
        return entries.sorted { $0.lastPathComponent < $1.lastPathComponent }
            .first { fm.fileExists(atPath: $0.appendingPathComponent("config.json").path) }
    }
}

/// The app's own SearXNG (D-033) as the search provider's origin: `SearXNGService` runs the
/// container, `MinionsWeb` only asks for the address and says when to stop.
public struct ManagedSearXNG: SearXNGOriginSource {
    public let service: SearXNGService
    public init(service: SearXNGService = SearXNGService()) { self.service = service }
    public func origin() async throws -> URL { try await service.origin() }
    public func stop() async { await service.stop() }
}

extension SearchChoice {
    /// The `--searxng` value: `managed` for the app's own instance, else the user's address.
    public static func parse(searxng: String?) throws(WebError) -> SearchChoice {
        guard let searxng else { return .duckDuckGo }
        if searxng.trimmingCharacters(in: .whitespaces).lowercased() == managedKeyword {
            return .managedSearXNG(ManagedSearXNG())
        }
        return .searxng(try SearXNG.origin(searxng))
    }
}

/// Runs a trivial computation on the GPU: proves the metallib is found and Metal works.
public enum MLXSmoke {
    public static func run() -> Float {
        let a = MLXArray([1, 2, 3, 4] as [Float])
        return (a * a).sum().item(Float.self)
    }
}
