import CryptoKit
import Foundation
import MLXHuggingFace
import MLXLMCommon
import MinionsEngine
import Tokenizers

/// The Hugging Face tokenizer loader, except that a chat template swift-jinja can't parse is
/// fixed first (`ChatTemplateCompat`, D-132). The model folder is never written: the tokenizer
/// is read from a folder in Caches holding links to the model's files and the fixed template.
struct CompatTokenizerLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        let folder = try Self.folder(for: directory)
        let upstream = try await Tokenizers.AutoTokenizer.from(modelFolder: folder)
        return #adaptHuggingFaceTokenizer(upstream)
    }

    /// `directory` itself, or a shadow folder whose `chat_template.jinja` is fixed.
    static func folder(for directory: URL) throws -> URL {
        let template = directory.appendingPathComponent("chat_template.jinja")
        guard let text = try? String(contentsOf: template, encoding: .utf8),
            let fixed = ChatTemplateCompat.fixed(text)
        else { return directory }

        let fm = FileManager.default
        let key = SHA256.hash(data: Data((directory.standardizedFileURL.path + "\n" + fixed).utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
        let shadow = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MLX-Minions/templates/\(key)", isDirectory: true)
        if fm.fileExists(atPath: shadow.appendingPathComponent("chat_template.jinja").path) {
            return shadow
        }
        try? fm.removeItem(at: shadow)
        try fm.createDirectory(at: shadow, withIntermediateDirectories: true)
        for name in try fm.contentsOfDirectory(atPath: directory.path)
        where name != "chat_template.jinja" && !name.hasSuffix(".safetensors") {
            try fm.createSymbolicLink(
                at: shadow.appendingPathComponent(name),
                withDestinationURL: directory.appendingPathComponent(name)
            )
        }
        try fixed.write(
            to: shadow.appendingPathComponent("chat_template.jinja"),
            atomically: true,
            encoding: .utf8
        )
        return shadow
    }
}
