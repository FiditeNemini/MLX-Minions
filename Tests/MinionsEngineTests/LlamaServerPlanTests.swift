import Foundation
import Testing

@testable import MinionsEngine

// llama-engine (D-039): which folders are GGUF models, and how their llama-server is started.

@Suite struct LlamaServerPlanTests {
    private func folder(_ files: [String: Int]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gguf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, size) in files {
            try Data(count: size).write(to: dir.appendingPathComponent(name))
        }
        return dir
    }

    @Test func aFolderWithOneGGUFIsAModelAndItsProjectorIsFound() throws {
        let dir = try folder(["Qwen-Q8_0.gguf": 30, "mmproj-Qwen-F16.gguf": 10, "README.md": 1])
        let files = try #require(LlamaServerPlan.files(in: dir))
        #expect(files.model.lastPathComponent == "Qwen-Q8_0.gguf")
        #expect(files.projector?.lastPathComponent == "mmproj-Qwen-F16.gguf")
        #expect(LlamaServerPlan.weightBytes(dir) == 40)
    }

    // Some repos name the projector "<model>-mmproj-F16.gguf": "mmproj" anywhere in the name.
    @Test func aProjectorNamedAfterItsModelIsFound() throws {
        let dir = try folder(["Qwen-Q8_0.gguf": 30, "Qwen-mmproj-F16.gguf": 10])
        let files = try #require(LlamaServerPlan.files(in: dir))
        #expect(files.model.lastPathComponent == "Qwen-Q8_0.gguf")
        #expect(files.projector?.lastPathComponent == "Qwen-mmproj-F16.gguf")
    }

    @Test func notAModel() throws {
        #expect(LlamaServerPlan.files(in: try folder(["README.md": 1])) == nil)
        #expect(LlamaServerPlan.files(in: try folder(["mmproj-x.gguf": 1])) == nil)
        // Two model files: which one is meant isn't clear, so it isn't offered.
        #expect(LlamaServerPlan.files(in: try folder(["a.gguf": 1, "b.gguf": 1])) == nil)
        // An MLX folder (config.json) stays MLX even with a stray .gguf beside it.
        #expect(LlamaServerPlan.files(in: try folder(["config.json": 1, "a.gguf": 1])) == nil)
    }

    @Test func splitModelsUseTheirFirstPart() throws {
        let dir = try folder(["m-00002-of-00002.gguf": 5, "m-00001-of-00002.gguf": 5])
        #expect(LlamaServerPlan.files(in: dir)?.model.lastPathComponent == "m-00001-of-00002.gguf")
    }

    @Test func argumentsListenOnLoopbackWithToolsAndNoWebPage() {
        let args = LlamaServerPlan.arguments(
            model: URL(fileURLWithPath: "/m/a.gguf"),
            projector: URL(fileURLWithPath: "/m/mmproj.gguf"),
            port: 51234,
            parallel: 3,
            contextPerSlot: 8192
        )
        func value(_ flag: String) -> String? { args.firstIndex(of: flag).map { args[$0 + 1] } }
        #expect(value("--host") == "127.0.0.1")
        #expect(value("--port") == "51234")
        #expect(value("--model") == "/m/a.gguf")
        #expect(value("--mmproj") == "/m/mmproj.gguf")
        #expect(value("--parallel") == "3")
        #expect(value("--ctx-size") == "24576")
        #expect(args.contains("--jinja"))
        #expect(args.contains("--no-webui"))
        // The key travels in the environment, never on the command line (`ps` shows arguments).
        #expect(!args.contains("--api-key"))
        #expect(LlamaServerPlan.environment(apiKey: "k")["LLAMA_API_KEY"] == "k")
    }
}
