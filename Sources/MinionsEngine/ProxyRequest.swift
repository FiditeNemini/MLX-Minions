import Foundation
import MinionsCore

// ST-004: the request head a client (WebKit) sends the egress proxy, parsed strictly. Two forms
// only: `CONNECT host:port` for HTTPS (the proxy then tunnels bytes it cannot read) and an
// absolute `http://` URL for plain HTTP (forwarded in origin form with the proxy's own headers
// and hop-by-hop headers removed, one request per upstream connection). Anything ambiguous that
// could smuggle a second request past the check (folded headers, two lengths, a length and a
// chunked body, other transfer codings) is refused, as is anything that is not ASCII.

public enum ProxyMethod: String, Sendable {
    case connect = "CONNECT"
    case get = "GET"
    case head = "HEAD"
    case post = "POST"
}

public enum ProxyRequestError: Error, Equatable, Sendable {
    case incomplete
    case tooLarge
    case malformed(String)
    case unsupported(String)
}

public struct ProxyRequest: Sendable, Equatable {
    public static let maxHeadBytes = 16 * 1024
    public static let maxHeaders = 100

    public var method: ProxyMethod
    /// As written: a name, an IPv4 literal or a bracketed IPv6 literal.
    public var host: String
    public var port: Int
    /// The origin-form target for plain HTTP (`/path?query`); empty for CONNECT.
    public var target: String
    /// The proxy password from `Proxy-Authorization: Basic`, if any.
    public var credential: String?
    /// The headers to forward, in order, without Host and without proxy or hop-by-hop headers.
    public var headers: [(name: String, value: String)]

    public static func == (lhs: ProxyRequest, rhs: ProxyRequest) -> Bool {
        lhs.method == rhs.method && lhs.host == rhs.host && lhs.port == rhs.port && lhs.target == rhs.target
            && lhs.credential == rhs.credential
            && lhs.headers.map { "\($0.name):\($0.value)" } == rhs.headers.map { "\($0.name):\($0.value)" }
    }

    /// The length of the head (through the blank line) at the start of `data`, or nil while it
    /// is not complete.
    public static func headLength(in data: Data) -> Int? {
        let bytes = [UInt8](data.prefix(maxHeadBytes + 4))
        guard bytes.count >= 4 else { return nil }
        for index in 0...(bytes.count - 4)
        where bytes[index] == 13 && bytes[index + 1] == 10 && bytes[index + 2] == 13 && bytes[index + 3] == 10
        {
            return index + 4
        }
        return nil
    }

    static let hopByHop: Set<String> = [
        "connection", "proxy-connection", "keep-alive", "proxy-authorization", "proxy-authenticate", "te",
        "trailer", "upgrade", "host",
    ]

    public static func parse(_ data: Data) throws(ProxyRequestError) -> ProxyRequest {
        guard let length = headLength(in: data) else {
            throw data.count > maxHeadBytes ? .tooLarge : .incomplete
        }
        guard length <= maxHeadBytes else { throw .tooLarge }
        let bytes = [UInt8](data.prefix(length - 2))  // keep each line's CRLF, drop the blank line's
        // ASCII only; CR and LF only as CRLF line ends; no other control character but tab.
        for (index, byte) in bytes.enumerated() {
            switch byte {
            case 13:
                guard index + 1 < bytes.count, bytes[index + 1] == 10 else { throw .malformed("bare CR") }
            case 10: guard index > 0, bytes[index - 1] == 13 else { throw .malformed("bare LF") }
            case 9, 32...126: continue
            default: throw .malformed("character")
            }
        }
        var lines = String(decoding: bytes, as: UTF8.self).components(separatedBy: "\r\n")
        if lines.last == "" { lines.removeLast() }
        guard let requestLine = lines.first else { throw .malformed("empty") }
        let headerLines = lines.dropFirst()
        guard headerLines.count <= maxHeaders else { throw .tooLarge }

        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3 else { throw .malformed("request line") }
        guard parts[2] == "HTTP/1.1" else { throw .unsupported("version") }
        guard let method = ProxyMethod(rawValue: String(parts[0])) else { throw .unsupported("method") }

        var request = ProxyRequest(
            method: method,
            host: "",
            port: 0,
            target: "",
            credential: nil,
            headers: []
        )
        if method == .connect {
            (request.host, request.port) = try authority(String(parts[1]))
        } else {
            try request.readAbsolute(String(parts[1]))
        }

        var lengths = 0
        var chunked = false
        var dropped = hopByHop
        var kept: [(String, String)] = []
        for line in headerLines {
            guard let first = line.first, first != " ", first != "\t" else {
                throw .malformed("folded header")
            }
            guard let colon = line.firstIndex(of: ":") else { throw .malformed("header") }
            let name = String(line[..<colon])
            guard !name.isEmpty, name.allSatisfy(isTokenCharacter) else { throw .malformed("header name") }
            let value = line[line.index(after: colon)...].trimmingCharacters(
                in: CharacterSet(charactersIn: " \t")
            )
            let lower = name.lowercased()
            switch lower {
            case "content-length":
                lengths += 1
                guard !value.isEmpty, value.count <= 15, value.allSatisfy(\.isASCIIDigit) else {
                    throw .malformed("content length")
                }
            case "transfer-encoding":
                guard value.lowercased() == "chunked", !chunked else { throw .unsupported("transfer coding") }
                chunked = true
            case "proxy-authorization":
                request.credential = Self.basicPassword(value)
            case "connection":
                for token in value.split(separator: ",") {
                    dropped.insert(token.trimmingCharacters(in: .whitespaces).lowercased())
                }
            default: break
            }
            kept.append((name, value))
        }
        guard lengths <= 1 else { throw .malformed("two content lengths") }
        guard !(lengths == 1 && chunked) else { throw .malformed("length and chunked") }
        // A tunnel request has no body; GET and HEAD may not stream one.
        if method == .connect && (lengths > 0 || chunked) { throw .unsupported("body") }
        if (method == .get || method == .head) && chunked { throw .unsupported("body") }
        request.headers = kept.filter { !dropped.contains($0.0.lowercased()) }
        return request
    }

    /// The head to send upstream for plain HTTP: origin form, the real Host, the client's other
    /// end-to-end headers, and `Connection: close`.
    public func forwardHead() -> Data {
        var text = "\(method.rawValue) \(target) HTTP/1.1\r\n"
        text += "Host: \(port == 80 ? host : "\(host):\(port)")\r\n"
        for (name, value) in headers { text += "\(name): \(value)\r\n" }
        text += "Connection: close\r\n\r\n"
        return Data(text.utf8)
    }

    private mutating func readAbsolute(_ raw: String) throws(ProxyRequestError) {
        let lower = raw.lowercased()
        if lower.hasPrefix("https://") { throw .unsupported("https without CONNECT") }
        guard lower.hasPrefix("http://") else {
            throw raw.hasPrefix("/") ? .unsupported("origin form") : .unsupported("scheme")
        }
        guard let parts = URLComponents(string: raw), let host = parts.percentEncodedHost, !host.isEmpty
        else {
            throw .malformed("URL")
        }
        guard parts.user == nil, parts.password == nil else { throw .malformed("credentials in URL") }
        let port = parts.port ?? 80
        guard (1...65_535).contains(port) else { throw .malformed("port") }
        self.host = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        self.port = port
        let path = parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath
        target = path + (parts.percentEncodedQuery.map { "?" + $0 } ?? "")
    }

    static func authority(_ raw: String) throws(ProxyRequestError) -> (String, Int) {
        guard let colon = raw.lastIndex(of: ":") else { throw .malformed("no port") }
        let host = String(raw[..<colon])
        let portText = raw[raw.index(after: colon)...]
        guard !portText.isEmpty, portText.count <= 5, portText.allSatisfy(\.isASCIIDigit),
            let port = Int(portText),
            (1...65_535).contains(port)
        else { throw .malformed("port") }
        if host.hasPrefix("[") {
            guard host.hasSuffix("]"), IPAddress(host) != nil else { throw .malformed("IPv6 literal") }
        } else {
            guard !host.isEmpty, !host.contains(":"), !host.contains("@"),
                host.allSatisfy({
                    $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_")
                })
            else { throw .malformed("host") }
        }
        return (host, port)
    }

    static func basicPassword(_ value: String) -> String? {
        let parts = value.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "basic",
            let data = Data(base64Encoded: String(parts[1])),
            let pair = String(data: data, encoding: .utf8), let colon = pair.firstIndex(of: ":")
        else { return nil }
        let password = String(pair[pair.index(after: colon)...])
        return password.isEmpty ? nil : password
    }

    private static func isTokenCharacter(_ c: Character) -> Bool {
        c.isASCII && (c.isLetter || c.isNumber || "!#$%&'*+-.^_`|~".contains(c))
    }
}

extension Character {
    fileprivate var isASCIIDigit: Bool { isASCII && isNumber }
}
