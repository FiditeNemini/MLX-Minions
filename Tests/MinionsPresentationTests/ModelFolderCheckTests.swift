import Foundation
import Testing

@testable import MinionsPresentation

// UAT 23 Nov: Settings ▸ Models ▸ Add Model… copies an MLX model folder in after checking it.
@Suite struct ModelFolderCheckTests {
    @Test func anMLXFolderNeedsConfigWeightsAndATokenizer() {
        let good = ["config.json", "tokenizer.json", "model-00001-of-00002.safetensors", "README.md"]
        #expect(ModelFolderCheck.problem(files: good, name: "Qwen3-8B-4bit", existing: []) == nil)
        #expect(
            ModelFolderCheck.problem(files: ["tokenizer.json", "a.safetensors"], name: "m", existing: [])
                == "It has no config.json or .gguf file, so it isn't a model folder."
        )
        #expect(
            ModelFolderCheck.problem(
                files: ["config.json", "tokenizer.json", "model.gguf"],
                name: "m",
                existing: []
            )
                == "It has no .safetensors weights, so it isn't an MLX model folder."
        )
        #expect(
            ModelFolderCheck.problem(files: ["config.json", "w.safetensors"], name: "m", existing: [])
                == "It has no tokenizer (tokenizer.json or tokenizer_config.json)."
        )
        #expect(
            ModelFolderCheck.problem(files: good, name: "Qwen3-8B-4bit", existing: ["qwen3-8b-4bit"])
                == "A model named “Qwen3-8B-4bit” is already installed."
        )
        #expect(ModelFolderCheck.problem(files: good, name: ".hidden", existing: []) != nil)
    }

    // D-039: GGUF folders run on llama-server.
    @Test func aGGUFFolderNeedsOneModelFileAndAtMostOneProjector() {
        #expect(
            ModelFolderCheck.problem(files: ["Qwen-Q8_0.gguf", "mmproj-F16.gguf"], name: "q", existing: [])
                == nil
        )
        #expect(
            ModelFolderCheck.problem(
                files: ["m-00001-of-00002.gguf", "m-00002-of-00002.gguf"],
                name: "q",
                existing: []
            )
                == nil
        )
        #expect(
            ModelFolderCheck.problem(files: ["a.gguf", "b.gguf"], name: "q", existing: [])
                == "It has 2 GGUF model files; keep one model per folder."
        )
        #expect(
            ModelFolderCheck.problem(files: ["mmproj-F16.gguf"], name: "q", existing: [])
                == "It has only a vision projector (mmproj), no GGUF model file."
        )
        #expect(ModelFolderCheck.problem(files: ["a.gguf"], name: "q", existing: ["Q"]) != nil)
        // "<model>-mmproj-F16.gguf" is a projector too, not a second model.
        #expect(
            ModelFolderCheck.problem(
                files: ["Qwen-Q8_0.gguf", "Qwen-MMPROJ-F16.gguf"],
                name: "q",
                existing: []
            )
                == nil
        )
    }
}
