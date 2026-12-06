import Foundation
import Testing

@testable import MinionsEngine

// gguf-slot (D-098): a GGUF model's trained context comes from its header
// (`<general.architecture>.context_length`), so its server and context picker follow the model
// instead of a fixed 16K. Untrusted file: bounded reads, nil on anything unexpected.
@Suite struct GGUFMetadataTests {
    private enum V {
        case u32(UInt32)
        case u64(UInt64)
        case string(String)
        case strings([String])
    }

    private func gguf(_ pairs: [(String, V)]) -> Data {
        var d = Data("GGUF".utf8)
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func str(_ s: String) {
            u64(UInt64(s.utf8.count))
            d.append(contentsOf: Array(s.utf8))
        }
        u32(3)
        u64(0)
        u64(UInt64(pairs.count))
        for (key, value) in pairs {
            str(key)
            switch value {
            case .u32(let v):
                u32(4)
                u32(v)
            case .u64(let v):
                u32(10)
                u64(v)
            case .string(let s):
                u32(8)
                str(s)
            case .strings(let list):
                u32(9)
                u32(8)
                u64(UInt64(list.count))
                list.forEach(str)
            }
        }
        return d
    }

    @Test func readsTheArchitecturesContextLength() {
        let data = gguf([
            ("general.architecture", .string("qwen3next")),
            ("general.name", .string("Flash")),
            ("tokenizer.ggml.tokens", .strings(["a", "b", "c"])),
            ("qwen3next.context_length", .u32(262_144)),
        ])
        #expect(GGUFMetadata.contextLength(data) == 262_144)
        let wide = gguf([("general.architecture", .string("llama")), ("llama.context_length", .u64(131_072))])
        #expect(GGUFMetadata.contextLength(wide) == 131_072)
    }

    @Test func anythingUnexpectedIsNil() {
        #expect(GGUFMetadata.contextLength(Data("nope".utf8)) == nil)
        #expect(GGUFMetadata.contextLength(gguf([("general.architecture", .string("llama"))])) == nil)
        let truncated = gguf([
            ("general.architecture", .string("llama")), ("llama.context_length", .u32(8192)),
        ])
        #expect(GGUFMetadata.contextLength(truncated.prefix(truncated.count - 2)) == nil)
        // A string length larger than the data is refused, not trusted.
        var bad = Data("GGUF".utf8)
        bad.append(
            contentsOf: [3, 0, 0, 0] + [UInt8](repeating: 0, count: 8) + [1] + [UInt8](repeating: 0, count: 7)
        )
        bad.append(contentsOf: [UInt8](repeating: 0xFF, count: 8))
        #expect(GGUFMetadata.contextLength(bad) == nil)
    }
}
