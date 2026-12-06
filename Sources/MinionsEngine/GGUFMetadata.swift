import Foundation

/// gguf-slot (D-098): reads a GGUF model's trained context length from its header
/// (`<general.architecture>.context_length`). The file is untrusted: every length is checked
/// against the bytes there are, and anything unexpected gives nil (the default limit applies).
public enum GGUFMetadata {
    /// Bytes read from the start of the file: the architecture keys come before the tokenizer.
    public static let headBytes = 8 * 1024 * 1024
    static let maxKeys = 100_000
    static let maxStringBytes = 1 << 20

    /// The context length in the first `headBytes` of `file`, if it can be read.
    public static func contextLength(file: URL) -> Int? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: headBytes) else { return nil }
        return contextLength(head)
    }

    public static func contextLength(_ data: Data) -> Int? {
        var reader = Reader(bytes: [UInt8](data))
        guard reader.take(4) == Array("GGUF".utf8), let version = reader.u32(), (2...3).contains(version),
            reader.u64() != nil, let count = reader.u64(), count <= UInt64(maxKeys)
        else { return nil }
        var architecture: String?
        var lengths: [String: Int] = [:]
        for _ in 0..<count {
            guard let key = reader.string(), let type = reader.u32() else { return nil }
            if key == "general.architecture", type == 8 {
                guard let value = reader.string() else { return nil }
                architecture = value
            } else if key.hasSuffix(".context_length"), let value = reader.integer(type) {
                lengths[key] = value
            } else if !reader.skip(type) {
                return nil
            }
            if let architecture, let found = lengths[architecture + ".context_length"] {
                return found > 0 ? found : nil
            }
        }
        return nil
    }

    private struct Reader {
        let bytes: [UInt8]
        var at = 0

        mutating func take(_ n: Int) -> [UInt8]? {
            guard n >= 0, n <= bytes.count - at else { return nil }
            defer { at += n }
            return Array(bytes[at..<(at + n)])
        }

        mutating func little(_ n: Int) -> UInt64? {
            guard let raw = take(n) else { return nil }
            return raw.enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
        }

        mutating func u32() -> UInt32? { little(4).map { UInt32($0) } }
        mutating func u64() -> UInt64? { little(8) }

        mutating func string() -> String? {
            guard let n = u64(), n <= UInt64(GGUFMetadata.maxStringBytes), let raw = take(Int(n)) else {
                return nil
            }
            return String(decoding: raw, as: UTF8.self)
        }

        /// An unsigned or signed integer value of GGUF type `type`, if it is one.
        mutating func integer(_ type: UInt32) -> Int? {
            switch type {
            case 4: return u32().map(Int.init)
            case 5: return u32().map { Int(Int32(bitPattern: $0)) }
            case 10: return u64().flatMap { $0 <= UInt64(Int.max) ? Int($0) : nil }
            case 11: return u64().map { Int(Int64(bitPattern: $0)) }
            default: return nil
            }
        }

        static func width(_ type: UInt32) -> Int? {
            switch type {
            case 0, 1, 7: 1
            case 2, 3: 2
            case 4, 5, 6: 4
            case 10, 11, 12: 8
            default: nil
            }
        }

        mutating func skip(_ type: UInt32) -> Bool {
            if let width = Self.width(type) { return take(width) != nil }
            switch type {
            case 8: return string() != nil
            case 9:
                guard let element = u32(), let n = u64(), n <= UInt64(bytes.count) else { return false }
                if let width = Self.width(element) {
                    let total = n.multipliedReportingOverflow(by: UInt64(width))
                    return !total.overflow && total.partialValue <= UInt64(bytes.count - at)
                        && take(Int(total.partialValue)) != nil
                }
                guard element == 8 else { return false }  // nested arrays: not in model headers
                for _ in 0..<n where string() == nil { return false }
                return true
            default: return false
            }
        }
    }
}
