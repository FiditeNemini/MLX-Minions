import Foundation
import MinionsCore

// ST-004: the egress proxy resolves names itself, through Google Public DNS (over HTTPS, RFC 8484,
// so the message ID is 0), never the Mac's resolver. This is the wire format: a query for one
// name's A or AAAA records, and a strict, bounded decoder for the answer. The answer is
// untrusted input: every offset is checked, compression pointers may only point backwards, the
// CNAME chain and the answer count are capped, and only records on the chain from the asked name
// count (an extra answer for another name is ignored).

public enum DNSRecordType: UInt16, Sendable {
    case a = 1
    case aaaa = 28
    static let cname: UInt16 = 5
}

public enum DNSError: Error, Equatable, Sendable {
    case badName
    case malformed(String)
    case notAnAnswer
    case truncated
    case serverFailure
    case chainTooLong
    case tooManyAnswers
}

public enum DNSMessage {
    public static let maxMessageBytes = 65_535
    public static let maxAnswers = 64
    public static let maxCNAMEChain = 8
    static let maxPointerJumps = 16

    /// A recursive query (RD set) for `name`'s records of `type`, ID 0.
    public static func query(name: String, type: DNSRecordType) throws(DNSError) -> Data {
        var out: [UInt8] = [0, 0, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]
        out += try encode(name)
        out += [UInt8(type.rawValue >> 8), UInt8(type.rawValue & 0xFF), 0, 1]
        return Data(out)
    }

    static func encode(_ name: String) throws(DNSError) -> [UInt8] {
        var name = name.lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        guard !name.isEmpty, name.utf8.count <= 253 else { throw .badName }
        var out: [UInt8] = []
        for label in name.split(separator: ".", omittingEmptySubsequences: false) {
            let bytes = Array(label.utf8)
            guard (1...63).contains(bytes.count) else { throw .badName }
            out.append(UInt8(bytes.count))
            out += bytes
        }
        return out + [0]
    }

    /// The addresses of `type` that `name` resolves to, following CNAMEs. NXDOMAIN and "no such
    /// record" are an empty list; any other server error throws.
    public static func addresses(in data: Data, name: String, type: DNSRecordType, id: UInt16 = 0)
        throws(DNSError) -> [IPAddress]
    {
        let bytes = [UInt8](data)
        guard bytes.count >= 12, bytes.count <= maxMessageBytes else { throw .malformed("size") }
        var reader = Reader(bytes: bytes)
        let messageID = try reader.u16()
        let flags = try reader.u16()
        guard messageID == id, flags & 0x8000 != 0, (flags >> 11) & 0xF == 0 else { throw .notAnAnswer }
        guard flags & 0x0200 == 0 else { throw .truncated }
        switch flags & 0x000F {
        case 0: break
        case 3: return []
        default: throw .serverFailure
        }
        let questions = try reader.u16()
        let answers = Int(try reader.u16())
        _ = try reader.u16()  // authority
        _ = try reader.u16()  // additional
        guard questions == 1 else { throw .notAnAnswer }
        guard answers <= maxAnswers else { throw .tooManyAnswers }

        let asked = try decodedName(name)
        guard try reader.name() == asked, try reader.u16() == type.rawValue, try reader.u16() == 1 else {
            throw .notAnAnswer
        }

        var aliases: [String: String] = [:]
        var found: [(owner: String, address: IPAddress)] = []
        for _ in 0..<answers {
            let owner = try reader.name()
            let recordType = try reader.u16()
            let recordClass = try reader.u16()
            _ = try reader.u32()  // TTL: not cached here
            let length = Int(try reader.u16())
            let start = reader.offset
            guard start + length <= bytes.count else { throw .malformed("record length") }
            defer { reader.offset = start + length }
            guard recordClass == 1 else { continue }
            switch recordType {
            case DNSRecordType.cname:
                var inner = reader
                let target = try inner.name()
                guard inner.offset == start + length else { throw .malformed("CNAME length") }
                if aliases[owner] == nil { aliases[owner] = target }
            case DNSRecordType.a.rawValue where type == .a:
                guard length == 4 else { throw .malformed("A length") }
                found.append((owner, .v4(Array(bytes[start..<start + 4]))))
            case DNSRecordType.aaaa.rawValue where type == .aaaa:
                guard length == 16 else { throw .malformed("AAAA length") }
                found.append((owner, .v6(Array(bytes[start..<start + 16]))))
            default:
                continue
            }
        }

        var current = asked
        var hops = 0
        while let next = aliases[current] {
            hops += 1
            guard hops <= maxCNAMEChain else { throw .chainTooLong }
            current = next
        }
        return found.filter { $0.owner == current }.map(\.address)
    }

    /// The asked name in the decoder's form (lower case, no trailing dot).
    static func decodedName(_ name: String) throws(DNSError) -> String {
        let encoded = try encode(name)
        var reader = Reader(bytes: encoded)
        return try reader.name()
    }

    struct Reader {
        let bytes: [UInt8]
        var offset = 0

        mutating func u16() throws(DNSError) -> UInt16 {
            guard offset + 2 <= bytes.count else { throw .malformed("short") }
            defer { offset += 2 }
            return UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
        }

        mutating func u32() throws(DNSError) -> UInt32 {
            let high = UInt32(try u16())
            return high << 16 | UInt32(try u16())
        }

        /// A name, following compression pointers that point strictly backwards; leaves `offset`
        /// after the name as written at the current position.
        mutating func name() throws(DNSError) -> String {
            var labels: [String] = []
            var total = 0
            var position = offset
            var resume: Int?
            var jumps = 0
            while true {
                guard position < bytes.count else { throw .malformed("name past the end") }
                let length = bytes[position]
                switch length & 0xC0 {
                case 0x00:
                    if length == 0 {
                        offset = resume ?? position + 1
                        return labels.joined(separator: ".")
                    }
                    let end = position + 1 + Int(length)
                    guard end <= bytes.count else { throw .malformed("label past the end") }
                    total += Int(length) + 1
                    guard total <= 255 else { throw .malformed("name too long") }
                    labels.append(String(decoding: bytes[(position + 1)..<end], as: UTF8.self).lowercased())
                    position = end
                case 0xC0:
                    guard position + 1 < bytes.count else { throw .malformed("pointer past the end") }
                    let target = Int(length & 0x3F) << 8 | Int(bytes[position + 1])
                    guard target < position else { throw .malformed("pointer not backwards") }
                    jumps += 1
                    guard jumps <= DNSMessage.maxPointerJumps else { throw .malformed("too many pointers") }
                    if resume == nil { resume = position + 2 }
                    position = target
                default:
                    throw .malformed("label type")
                }
            }
        }
    }
}
