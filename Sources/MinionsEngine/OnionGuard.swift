import CryptoKit
import Foundation

// p8-exits slice D (ST-005, D-056): onion sites through the managed exit's Tor, behind a content
// guard. Behavioural spec: Minions' docs/EGRESS_EXITS.md ("Illegal-material guard", the per-task
// onion grant, text-only results). Designed fresh: the guard is pure and lives here; the fetch
// (a SOCKS5 tunnel to Tor by name, never resolved locally) lives in MinionsWeb.
//
// Rules: checksum-valid v3 names only, no subdomains; HTTP to port 80 or HTTPS to 443, with TLS
// made by the fetcher itself (no opaque CONNECT, so every byte passes the guard, D-058); GET with no body, no cookies, identity encoding; the reply must declare an
// allowed text type, sniff as text and fit in 5 MiB; only Content-Type and Location are kept;
// redirects only to another onion URL that passes the same rules. Text extraction drops scripts,
// styles, images, SVG, `<picture>`, markdown images and every `data:` URI before the model
// sees anything. The guard filters types, not meaning: the grant and labels are the other half.

/// Why an onion request was refused. Raw values are audit labels: add, never rename.
public enum OnionRefusal: String, Error, Equatable, Sendable {
    case badName = "onion_name"
    case port = "onion_port"
    case httpsNotSupported = "onion_https"
    case notText = "onion_not_text"
    case encoded = "onion_encoded"
    case tooLarge = "onion_too_large"
    case malformed = "onion_malformed"
    case redirect = "onion_redirect"
    case notGranted = "onion_not_granted"
    case unavailable = "onion_unavailable"
    /// rt-006: onion pages are text only, so they are never rendered as screenshots.
    case textOnly = "onion_text_only"

    /// What the agent hears (it can act on it; no host detail).
    public var messageForModel: String {
        switch self {
        case .badName: "That isn't a valid onion address (only full v3 addresses, no subdomains)."
        case .port: "Onion sites are only opened on the standard ports (80 for http, 443 for https)."
        case .httpsNotSupported:
            "HTTPS onion addresses aren't supported yet; try the same address with http:// (Tor already encrypts onion traffic)."
        case .notText:
            "The onion site returned something other than text (images, files and media are refused)."
        case .encoded: "The onion site sent compressed content, which is refused."
        case .tooLarge: "The onion page is larger than 5 MB and was refused."
        case .malformed: "The onion site's reply couldn't be read."
        case .redirect: "The onion site redirected too often, or away from onion sites."
        case .notGranted: "This task doesn't have the Onion grant, so .onion sites can't be opened."
        case .unavailable:
            "Onion sites aren't available: the MLX-Minions exit with Tor isn't running (Settings ▸ Web ▸ Exit)."
        case .textOnly:
            "Onion sites are text only and are never rendered as screenshots; use web_fetch to read the page."
        }
    }
}

/// A checksum-valid v3 onion address (rend-spec-v3 §6): base32 of public key (32 bytes),
/// checksum (2) and version (3); checksum = SHA3-256(".onion checksum" ‖ key ‖ version)[0..<2].
public struct OnionAddress: Hashable, Sendable, CustomStringConvertible {
    public let host: String

    public init?(_ raw: String) {
        let host = raw.lowercased()
        guard host.hasSuffix(".onion") else { return nil }
        let label = host.dropLast(".onion".count)
        guard label.count == 56, !label.contains("."), let bytes = Self.base32(label), bytes.count == 35
        else { return nil }
        let key = bytes[0..<32]
        let version = bytes[34]
        guard version == 3 else { return nil }
        var input = Data(".onion checksum".utf8)
        input.append(contentsOf: key)
        input.append(version)
        let digest = Array(SHA3_256.hash(data: input))
        guard digest[0] == bytes[32], digest[1] == bytes[33] else { return nil }
        self.host = host
    }

    public var description: String { host }

    /// Whether a host is in the onion namespace at all (valid or not): such names are never
    /// looked up or sent anywhere but Tor.
    public static func isOnionHost(_ host: String) -> Bool {
        let lower = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return lower == "onion" || lower.hasSuffix(".onion")
    }

    static func base32<S: StringProtocol>(_ text: S) -> [UInt8]? {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)
        var out: [UInt8] = []
        var buffer = 0
        var bits = 0
        for c in text.utf8 {
            guard let value = alphabet.firstIndex(of: c) else { return nil }
            buffer = (buffer << 5) | value
            bits += 5
            if bits >= 8 {
                bits -= 8
                out.append(UInt8((buffer >> bits) & 0xFF))
            }
        }
        return out
    }
}

/// One onion GET: where to connect (through Tor, by name) and the exact request head.
public struct OnionRequest: Equatable, Sendable {
    public var host: String
    public var port: Int
    /// `https://` (D-058): TLS made by the fetcher through Tor, port 443.
    public var tls: Bool
    public var target: String
    public var head: String
}

/// A guarded onion reply: status, the few headers kept, and a text body.
public struct OnionResponse: Equatable, Sendable {
    public var status: Int
    /// Lowercased names; only `content-type` and `location`.
    public var headers: [String: String]
    public var body: Data
}

public enum OnionGuard {
    public static let maxBodyBytes = 5 << 20
    public static let maxHeadBytes = 64 << 10
    public static let maxRedirects = 3
    /// The most a fetch reads from the wire (head, body and chunk framing).
    public static let maxResponseBytes = maxBodyBytes + maxHeadBytes + (64 << 10)
    /// Tor Browser's user agent (a common one on onion sites; fixed, never the Mac's).
    static let userAgent = "Mozilla/5.0 (Windows NT 10.0; rv:128.0) Gecko/20100101 Firefox/128.0"
    static let textTypes: Set<String> = [
        "text/html", "text/plain", "text/xml", "text/css", "text/csv", "text/markdown",
        "application/xhtml+xml", "application/xml", "application/json", "application/ld+json",
        "application/rss+xml", "application/atom+xml",
    ]

    /// Checks an onion URL and builds its request.
    public static func request(for url: URL) throws(OnionRefusal) -> OnionRequest {
        guard let host = url.host(percentEncoded: false), let address = OnionAddress(host) else {
            throw .badName
        }
        let scheme = url.scheme?.lowercased()
        guard scheme == "http" || scheme == "https" else { throw .badName }
        let tls = scheme == "https"
        // D-058: HTTPS onion on 443 too; the same guard applies to what comes back.
        let port = tls ? 443 : 80
        guard url.port == nil || url.port == port else { throw .port }
        guard url.user == nil, url.password == nil else { throw .badName }
        var target = url.path(percentEncoded: true)
        if target.isEmpty { target = "/" }
        if let query = url.query(percentEncoded: true) { target += "?" + query }
        guard target.utf8.count <= 2048, target.hasPrefix("/"),
            !target.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F })
        else { throw .malformed }
        let head =
            "GET \(target) HTTP/1.1\r\nHost: \(address.host)\r\nUser-Agent: \(userAgent)\r\n"
            + "Accept: text/html,application/xhtml+xml,text/plain;q=0.9,*/*;q=0.1\r\n"
            + "Accept-Language: en-US,en;q=0.5\r\nAccept-Encoding: identity\r\nConnection: close\r\n\r\n"
        return OnionRequest(host: address.host, port: port, tls: tls, target: target, head: head)
    }

    /// Checks a whole reply as read from the wire (until the server closed or the cap).
    public static func response(_ raw: Data) throws(OnionRefusal) -> OnionResponse {
        let separator = Data("\r\n\r\n".utf8)
        guard let end = raw.prefix(maxHeadBytes).range(of: separator) else { throw .malformed }
        let headText = String(decoding: raw[raw.startIndex..<end.lowerBound], as: UTF8.self)
        var lines = headText.components(separatedBy: "\r\n")
        let statusLine = lines.removeFirst().split(separator: " ", maxSplits: 2)
        guard statusLine.count >= 2, statusLine[0].hasPrefix("HTTP/1."), let status = Int(statusLine[1]),
            (100...599).contains(status)
        else { throw .malformed }
        var all: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { throw .malformed }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            all[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        var kept: [String: String] = [:]
        if let location = all["location"] { kept["location"] = location }
        if (300...399).contains(status) { return OnionResponse(status: status, headers: kept, body: Data()) }

        if let encoding = all["content-encoding"]?.lowercased(), !encoding.isEmpty, encoding != "identity" {
            throw .encoded
        }
        guard let type = all["content-type"],
            let mime = type.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased(),
            textTypes.contains(mime)
        else { throw .notText }
        kept["content-type"] = type
        if let declared = all["content-length"].flatMap(Int.init), declared > maxBodyBytes { throw .tooLarge }

        var body = Data(raw[end.upperBound...])
        if all["transfer-encoding"]?.lowercased().contains("chunked") == true { body = try dechunk(body) }
        guard body.count <= maxBodyBytes else { throw .tooLarge }
        guard sniffsAsText(body.prefix(512)) else { throw .notText }
        return OnionResponse(status: status, headers: kept, body: body)
    }

    /// The next URL for a redirect, only when it is an onion URL the guard accepts.
    public static func redirect(_ response: OnionResponse, from base: URL) -> URL? {
        guard [301, 302, 303, 307, 308].contains(response.status),
            let location = response.headers["location"],
            let next = URL(string: location, relativeTo: base)?.absoluteURL,
            (try? request(for: next)) != nil
        else { return nil }
        return next
    }

    static func dechunk(_ data: Data) throws(OnionRefusal) -> Data {
        var out = Data()
        var index = data.startIndex
        let crlf = Data("\r\n".utf8)
        while index < data.endIndex {
            guard let lineEnd = data[index...].range(of: crlf) else { throw .malformed }
            let sizeText =
                String(decoding: data[index..<lineEnd.lowerBound], as: UTF8.self)
                .split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            guard let size = Int(sizeText, radix: 16), size >= 0 else { throw .malformed }
            if size == 0 { return out }
            let start = lineEnd.upperBound
            guard data.distance(from: start, to: data.endIndex) >= size else { throw .malformed }
            let stop = data.index(start, offsetBy: size)
            out.append(data[start..<stop])
            guard out.count <= maxBodyBytes else { throw .tooLarge }
            index = data.index(stop, offsetBy: 2, limitedBy: data.endIndex) ?? data.endIndex
        }
        return out
    }

    /// Text: no NUL bytes, no known binary signature, and mostly printable.
    static func sniffsAsText(_ prefix: Data) -> Bool {
        if prefix.isEmpty { return true }
        let bytes = Array(prefix)
        let signatures: [[UInt8]] = [
            [0x89, 0x50, 0x4E, 0x47], [0xFF, 0xD8, 0xFF], [0x47, 0x49, 0x46, 0x38], [0x25, 0x50, 0x44, 0x46],
            [0x50, 0x4B, 0x03, 0x04], [0x1F, 0x8B], [0x52, 0x49, 0x46, 0x46], [0x00, 0x00, 0x00],
        ]
        if signatures.contains(where: { bytes.starts(with: $0) }) { return false }
        if bytes.contains(0) { return false }
        let control = bytes.filter { $0 < 0x09 || ($0 > 0x0D && $0 < 0x20) || $0 == 0x7F }.count
        return control * 20 <= bytes.count
    }

    // MARK: - Text only

    /// Readable text from an onion page: images, media, scripts, styles and `data:` URIs removed.
    public static func textOnly(html: String) -> (title: String, markdown: String) {
        var text = html
        let title =
            first(#"<title[^>]*>(.*?)</title>"#, in: text).map {
                decodeEntities(strip(#"<[^>]*>"#, from: $0))
            }?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        for pattern in [
            #"<!--.*?-->"#, #"<head\b.*?</head>"#, #"<script\b.*?</script>"#, #"<style\b.*?</style>"#,
            #"<noscript\b.*?</noscript>"#, #"<svg\b.*?</svg>"#, #"<picture\b.*?</picture>"#,
            #"<video\b.*?</video>"#, #"<audio\b.*?</audio>"#, #"<object\b.*?</object>"#,
            #"<iframe\b.*?</iframe>"#, #"<template\b.*?</template>"#,
            #"<(img|source|embed|track|input|link|meta)\b[^>]*>"#,
        ] {
            text = strip(pattern, from: text)
        }
        for level in 1...6 {
            text = replace(
                #"<h\#(level)\b[^>]*>(.*?)</h\#(level)>"#,
                in: text,
                with: "\n\n" + String(repeating: "#", count: level) + " $1\n\n"
            )
        }
        text = replace(#"<a\b[^>]*href\s*=\s*["']([^"']*)["'][^>]*>(.*?)</a>"#, in: text, with: "$2 ($1)")
        text = replace(#"<li\b[^>]*>"#, in: text, with: "\n- ")
        text = replace(
            #"<(br|/p|p|/div|div|/tr|tr|/li|/ul|/ol|/table|hr|/blockquote|blockquote)\b[^>]*>"#,
            in: text,
            with: "\n"
        )
        // Inline tags go without a trace (blocks already became line breaks).
        text = replace(#"<[^>]*>"#, in: text, with: "")
        text = decodeEntities(text)
        // After decoding, so encoded forms are caught too.
        text = strip(#"!\[[^\]]*\]\([^)]*\)"#, from: text)
        text = strip(#"(?i)data:[^\s"'<>)]*"#, from: text)
        text = strip(#"\((?i:javascript):[^)]*\)"#, from: text)
        text = text.replacingOccurrences(of: "<", with: "‹").replacingOccurrences(of: ">", with: "›")
        let lines = text.components(separatedBy: "\n").map {
            $0.replacingOccurrences(of: #"[ \t\u{00A0}]+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
        }
        var out: [String] = []
        for line in lines where !(line.isEmpty && (out.last?.isEmpty ?? true)) { out.append(line) }
        return (title, out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Plain text, JSON, CSS and the like: the same `data:` and image-link stripping, no tags.
    public static func textOnly(plain: String) -> String {
        var text = strip(#"!\[[^\]]*\]\([^)]*\)"#, from: plain)
        text = strip(#"(?i)data:[^\s"'<>)]*"#, from: text)
        return text.components(separatedBy: "\n").map {
            $0.replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func regex(_ pattern: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators])
    }

    private static func strip(_ pattern: String, from text: String) -> String {
        replace(pattern, in: text, with: " ")
    }

    private static func replace(_ pattern: String, in text: String, with template: String) -> String {
        guard let regex = regex(pattern) else { return text }
        return regex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: template
        )
    }

    private static func first(_ pattern: String, in text: String) -> String? {
        guard let regex = regex(pattern),
            let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
            let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }

    static func decodeEntities(_ text: String) -> String {
        var out = text
        for (entity, value) in [
            ("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"),
        ] {
            out = out.replacingOccurrences(of: entity, with: value, options: .caseInsensitive)
        }
        if let numeric = regex(#"&#(x?)([0-9a-f]{1,6});"#) {
            let ns = out as NSString
            var result = ""
            var last = 0
            for match in numeric.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
                result += ns.substring(with: NSRange(location: last, length: match.range.location - last))
                let hex = ns.substring(with: match.range(at: 1)) == "x"
                let digits = ns.substring(with: match.range(at: 2))
                if let code = UInt32(digits, radix: hex ? 16 : 10), let scalar = Unicode.Scalar(code),
                    scalar.value >= 0x20
                {
                    result.unicodeScalars.append(scalar)
                }
                last = match.range.location + match.range.length
            }
            out = result + ns.substring(from: last)
        }
        return out.replacingOccurrences(of: "&amp;", with: "&", options: .caseInsensitive)
    }
}
