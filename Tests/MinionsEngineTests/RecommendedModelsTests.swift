import MinionsEngine
import Testing

@Suite struct RecommendedModelsTests {
    @Test func allFourDecodeValidateAndPointAtTheirFolder() throws {
        #expect(
            RecommendedModels.all.map(\.id) == [
                "Qwen4-35B-A3B-MLX-8bit", "Inkling-2-Mini-MLX-8bit", "Ornith-1.5-9B-MLX-8bit",
                "Qwen3.5-4B-MLX-8bit",
            ]
        )
        for entry in RecommendedModels.all {
            try entry.manifest.validate()
            #expect(entry.manifest.files.contains { $0.path == "config.json" })
            let url = try #require(entry.manifest.url(mirror: 0, path: "config.json"))
            #expect(
                url.absoluteString
                    == "https://huggingface.co/FiditeNemini/mlx-minions/resolve/\(entry.manifest.revision)/\(entry.id)/config.json"
            )
        }
    }
}
