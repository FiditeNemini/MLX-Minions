import MinionsCore
import MinionsStore
import Testing

@testable import MinionsEngine

@Test func stubEngineReportsItsCapabilities() throws {
    let caps = MinionsEngine(backend: StubBackend(), stores: try MinionsStores.inMemory()).capabilities
    #expect(caps.backend == "stub")
    #expect(caps.sandboxRuntime == "stub")
    #expect(caps.tools.contains("run_command"))
    #expect(BuiltinTools.all.first { $0.name == "web_search" }?.requires == .webSearch)
}
