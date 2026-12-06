import Foundation
import MinionsCore

/// Canned backend: no weights, no containers, no network. Keeps the app, CLI and tests runnable.
public struct StubBackend: EngineBackend {
    /// In-memory sandboxes, shared by every use of this backend value.
    public let sandboxes: StubSandboxRuntime

    public init(sandboxes: StubSandboxRuntime = StubSandboxRuntime()) {
        self.sandboxes = sandboxes
    }

    public var name: String { "stub" }
    public var model: any ChatModel { StubModel() }
    public var sandbox: any SandboxRuntime { sandboxes }
    public var web: any WebFetching { StubWeb() }
}

struct StubModel: ChatModel {
    var modelName: String { "stub-model" }

    func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.text("(stub) I would answer: \(request.messages.last?.content ?? "")"))
            continuation.yield(.finished(GenerationStats(promptTokens: 0, completionTokens: 0)))
            continuation.finish()
        }
    }
}
