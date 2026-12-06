import AppKit
import Foundation
import MLX
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import MLXVLM
import Tokenizers

/// rt-006 spike (D-076): does an installed MLX model see images through MLXVLM, and does loading
/// it that way change text-only output? `minions-mlx check-vision <model folder>`.
public enum VisionCheck {
    public struct Report: Sendable {
        public var visionAnswer: String
        public var visionSeconds: Double
        public var loadSeconds: Double
        public var textVLM: String
        public var textLLM: String?
        public var identical: Bool? { textLLM.map { $0 == textVLM } }
    }

    /// Whether `folder`'s config names a vision tower (`vision_config`) of a type MLXVLM knows.
    public static func isVisionCapable(_ folder: URL) -> Bool {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("config.json")),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            json["vision_config"] != nil, let type = json["model_type"] as? String
        else { return false }
        return [
            "qwen3_5", "qwen3_5_moe", "qwen3_vl", "qwen3_vl_moe", "qwen2_vl", "qwen2_5_vl", "gemma3",
            "gemma4",
            // D-134: Inkling 2 (MLXVLM's Inkling2, its checkpoints say `inkling2_loop`).
            "inkling2", "inkling2_loop",
            // D-133: Qwen4 MoE through MinionsMLX's own Qwen4VLModel.
            "qwen4_moe",
        ]
        .contains(type)
    }

    /// A 512×512 PNG: a red circle on white with a large number and a word, so the answer is
    /// checkable without a human looking.
    public static func testImage(number: Int, word: String, to url: URL) throws {
        let size = NSSize(width: 512, height: 512)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()
        NSColor.systemRed.setFill()
        NSBezierPath(ovalIn: NSRect(x: 96, y: 160, width: 320, height: 320)).fill()
        let big: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: 140), .foregroundColor: NSColor.white,
        ]
        NSString(string: "\(number)").draw(at: NSPoint(x: 176, y: 230), withAttributes: big)
        let small: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: 56), .foregroundColor: NSColor.black,
        ]
        NSString(string: word).draw(at: NSPoint(x: 120, y: 40), withAttributes: small)
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
            let png = rep.representation(using: .png, properties: [:])
        else { throw CocoaError(.fileWriteUnknown) }
        try png.write(to: url)
    }

    public static func run(model folder: URL, image: URL, question: String, compareText: Bool) async throws
        -> Report
    {
        let start = Date()
        await ModelTypes.register()
        let vlm = try await VLMModelFactory.shared.loadContainer(
            from: folder,
            using: CompatTokenizerLoader()
        )
        let loadSeconds = Date().timeIntervalSince(start)
        let askStart = Date()
        let visionAnswer = try await answer(
            vlm,
            UserInput(
                chat: [.user(question, images: [.url(image)])],
                additionalContext: ["enable_thinking": false]
            )
        )
        let visionSeconds = Date().timeIntervalSince(askStart)
        let textPrompt = "Name three prime numbers and say which is largest. Be brief."
        let textInput = {
            UserInput(chat: [.user(textPrompt)], additionalContext: ["enable_thinking": false])
        }
        let textVLM = try await answer(vlm, textInput())
        var textLLM: String?
        if compareText {
            let llm = try await LLMModelFactory.shared.loadContainer(
                from: folder,
                using: CompatTokenizerLoader()
            )
            textLLM = try await answer(llm, textInput())
        }
        return Report(
            visionAnswer: visionAnswer,
            visionSeconds: visionSeconds,
            loadSeconds: loadSeconds,
            textVLM: textVLM,
            textLLM: textLLM
        )
    }

    /// Greedy (temperature 0), 200 tokens: deterministic, so two loaders can be compared.
    private static func answer(_ container: ModelContainer, _ input: sending UserInput) async throws -> String
    {
        let prepared = try await container.prepare(input: input)
        let parameters = GenerateParameters(maxTokens: 200, temperature: 0)
        var text = ""
        for await piece in try await container.generate(input: prepared, parameters: parameters) {
            if case .chunk(let chunk) = piece { text += chunk }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
