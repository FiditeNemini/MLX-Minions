import Foundation
import MinionsCore
import MinionsEngine
import Synchronization

/// external-engine (D-101): a models-folder entry whose `engine.json` names a server on this Mac
/// or the local network. Nothing loads here: no weights, no memory admission, no eviction. The
/// key (if any) is read from the Keychain at each generation, so a change applies at once.
final class ExternalEngineModel: LibraryModel {
    let id: String
    let spec: ExternalEngineSpec
    /// The engine's API key by folder name (the app reads the Keychain); nil: none.
    let key: @Sendable (String) async -> String?
    private let count = Mutex(0)

    init(id: String, spec: ExternalEngineSpec, key: @escaping @Sendable (String) async -> String?) {
        self.id = id
        self.spec = spec
        self.key = key
    }

    var modelName: String { id }
    var generating: Int { count.withLock { $0 } }
    func load() async throws {}
    func unload() async {}
    func setParallel(_ n: Int) {}
    func setPromptCacheBytes(_ bytes: Int) {}
    func contextWindow(for modelID: String?) async -> Int? { spec.contextWindow }

    func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                count.withLock { $0 += 1 }
                defer { count.withLock { $0 -= 1 } }
                do {
                    let client = try spec.client(apiKey: await key(id))
                    for try await event in client.generate(request) { continuation.yield(event) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: EndpointAddress.explain(error, endpoint: spec.endpoint))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
