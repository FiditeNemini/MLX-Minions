import Foundation

/// What a PII hit is (spec §6). Each kind has its own placeholder in a redacted copy.
public enum PIIKind: String, Codable, Sendable, CaseIterable {
    case email
    /// `/Users/<name>/…`: this Mac's home folder or another account's.
    case homePath
    case userName
    case hostName
    case ipAddress
    case macAddress
    case phoneNumber
    /// Luhn-checked.
    case cardNumber
    /// API keys and tokens: `sk-`, `ghp_`, `hf_`, `AKIA…`, JWTs, long high-entropy strings.
    case secret
    case privateKey
    /// A name from the user's watch list.
    case watchedName
}

public struct PIIHit: Hashable, Sendable {
    public var kind: PIIKind
    public var match: String
    /// 1-based line, which in a JSONL file is the record (set by `scanLines`; 1 for `scan`).
    public var line: Int
    public var range: Range<String.Index>
}

/// Finds personal details in telemetry text, for the Log Reader's PII scan and redacted export.
/// Tuned for telemetry records: UUIDs, ISO dates, clock times, SHA-256 hex, version numbers,
/// loopback addresses and model names are not hits.
public struct PIIScanner: Sendable {
    public struct Context: Sendable {
        public var homeDirectory: String?
        public var userName: String?
        public var hostNames: [String]
        public var watchList: [String]

        public init(
            homeDirectory: String? = nil,
            userName: String? = nil,
            hostNames: [String] = [],
            watchList: [String] = []
        ) {
            self.homeDirectory = homeDirectory
            self.userName = userName
            self.hostNames = hostNames
            self.watchList = watchList
        }
    }

    public let context: Context
    private let rules: [Rule]

    private struct Rule: @unchecked Sendable {
        // NSRegularExpression is immutable and documented as safe to share between threads.
        let kind: PIIKind
        let regex: NSRegularExpression
        let accept: @Sendable (String) -> Bool
    }

    public init(context: Context) {
        self.context = context
        var rules: [Rule] = []
        func add(
            _ kind: PIIKind,
            _ pattern: String,
            _ options: NSRegularExpression.Options = [],
            accept: @escaping @Sendable (String) -> Bool = { _ in true }
        ) {
            if let re = try? NSRegularExpression(pattern: pattern, options: options) {
                rules.append(Rule(kind: kind, regex: re, accept: accept))
            }
        }
        // Order is priority when hits overlap at the same start: the more specific kind first.
        add(.privateKey, #"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----"#)
        add(.secret, #"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#)
        add(
            .secret,
            #"(?<![A-Za-z0-9])(?:sk-[A-Za-z0-9_-]{20,}|ghp_[A-Za-z0-9]{30,}|hf_[A-Za-z0-9]{30,}|AKIA[0-9A-Z]{16})(?![A-Za-z0-9])"#
        )
        add(.email, #"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#, .caseInsensitive)
        add(.homePath, #"/Users/(?!Shared(?:/|\b))[^/\s"'<>]+"#)
        add(.macAddress, #"\b(?:[0-9A-F]{2}:){5}[0-9A-F]{2}\b"#, .caseInsensitive)
        add(.ipAddress, #"\b(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)\b"#) {
            !["127.0.0.1", "0.0.0.0"].contains($0)
        }
        add(.ipAddress, #"(?<![0-9A-Fa-f:])(?:[0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{0,4}(?![0-9A-Fa-f:])"#) {
            Self.isIPv6($0)
        }
        // Not part of a decimal number: telemetry floats (`5.714593477019948`) can pass Luhn.
        add(.cardNumber, #"(?<![\d.])(?:\d[ -]?){12,18}\d(?!\d|\.\d)"#) { Luhn.isValid($0) }
        add(
            .phoneNumber,
            #"(?<![\w.])(?:\+\d{1,3}[ .-]?)?(?:\(\d{2,4}\)[ .-]?)?\d{3,4}[ .-]\d{3,4}(?:[ .-]\d{2,4})?(?![\w.])"#
        ) {
            let digits = $0.filter(\.isNumber).count
            return (9...15).contains(digits) && ($0.hasPrefix("+") || $0.hasPrefix("(") || digits >= 10)
        }
        add(.secret, #"(?<![A-Za-z0-9+/_=-])[A-Za-z0-9+/_=-]{32,}(?![A-Za-z0-9+/_=-])"#) {
            Self.looksRandom($0)
        }
        for host in context.hostNames.filter({ $0.count >= 3 }).sorted(by: { $0.count > $1.count }) {
            add(
                .hostName,
                "(?<![\\w-])" + NSRegularExpression.escapedPattern(for: host) + "(?![\\w-])",
                .caseInsensitive
            )
        }
        add(.hostName, #"(?<![\w.-])[A-Za-z0-9][A-Za-z0-9-]*\.local\b"#)
        if let user = context.userName, user.count >= 3 {
            add(
                .userName,
                "(?<![\\w<])" + NSRegularExpression.escapedPattern(for: user) + "(?![\\w>])",
                .caseInsensitive
            )
        }
        for name in context.watchList.map({ $0.trimmingCharacters(in: .whitespaces) }) where name.count >= 2 {
            add(
                .watchedName,
                "(?<!\\w)" + NSRegularExpression.escapedPattern(for: name) + "(?!\\w)",
                .caseInsensitive
            )
        }
        self.rules = rules
    }

    /// Every hit in `text`, in order, without overlaps (an earlier, then longer, hit wins).
    public func scan(_ text: String) -> [PIIHit] {
        var candidates: [(range: NSRange, rank: Int, kind: PIIKind)] = []
        let whole = NSRange(text.startIndex..., in: text)
        for (rank, rule) in rules.enumerated() {
            for m in rule.regex.matches(in: text, range: whole) {
                guard let r = Range(m.range, in: text), rule.accept(String(text[r])) else { continue }
                candidates.append((m.range, rank, rule.kind))
            }
        }
        candidates.sort {
            $0.range.location != $1.range.location
                ? $0.range.location < $1.range.location
                : $0.range.length != $1.range.length ? $0.range.length > $1.range.length : $0.rank < $1.rank
        }
        var hits: [PIIHit] = []
        var end = 0
        for c in candidates where c.range.location >= end {
            guard let r = Range(c.range, in: text) else { continue }
            hits.append(PIIHit(kind: c.kind, match: String(text[r]), line: 1, range: r))
            end = c.range.location + c.range.length
        }
        return hits
    }

    /// `scan` per line, with each hit's 1-based line (its record in a JSONL file).
    public func scanLines(_ text: String) -> [PIIHit] {
        var hits: [PIIHit] = []
        for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let lineText = String(line)
            for var hit in scan(lineText) {
                hit.line = index + 1
                // Ranges are into the whole text, so the reader can highlight in place.
                let offset = text.utf8.distance(from: text.startIndex, to: line.startIndex)
                let lo = lineText.utf8.distance(from: lineText.startIndex, to: hit.range.lowerBound) + offset
                let hi = lineText.utf8.distance(from: lineText.startIndex, to: hit.range.upperBound) + offset
                hit.range =
                    text.utf8.index(
                        text.startIndex,
                        offsetBy: lo
                    )..<text.utf8.index(text.startIndex, offsetBy: hi)
                hits.append(hit)
            }
        }
        return hits
    }

    static func isIPv6(_ s: String) -> Bool {
        guard s != "::1", s != "::", s.filter({ $0 == ":" }).count >= 2 else { return false }
        var addr = in6_addr()
        return inet_pton(AF_INET6, s, &addr) == 1
    }

    /// A long token that is likely a key: mixed case and digits, and high character entropy.
    /// Hex (hashes, UUIDs without dashes) and words joined by dashes don't qualify.
    static func looksRandom(_ s: String) -> Bool {
        guard s.contains(where: \.isUppercase), s.contains(where: \.isLowercase),
            s.contains(where: \.isNumber)
        else { return false }
        var counts: [Character: Int] = [:]
        for c in s { counts[c, default: 0] += 1 }
        let n = Double(s.count)
        let entropy = counts.values.reduce(0.0) { acc, k in
            let p = Double(k) / n
            return acc - p * log2(p)
        }
        return entropy >= 4.0
    }
}

/// The Luhn check digit test for card numbers; spaces and dashes are ignored.
public enum Luhn {
    public static func isValid(_ number: String) -> Bool {
        let digits = number.filter { $0 != " " && $0 != "-" }
        guard (13...19).contains(digits.count), digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber)
        else {
            return false
        }
        var sum = 0
        for (i, ch) in digits.reversed().enumerated() {
            var d = Int(String(ch)) ?? 0
            if i % 2 == 1 {
                d *= 2
                if d > 9 { d -= 9 }
            }
            sum += d
        }
        return sum % 10 == 0
    }
}

/// Writes the Log Reader's redacted copy (spec §6): each hit becomes a stable placeholder, the
/// same value getting the same one across every file of the bundle (`<email-1>`, `<ip-2>`). Paths
/// follow Help & Feedback's convention: this Mac's home folder → `<home>`, another account's →
/// `/Users/<user>`; the account name → `<user>`, host names → `<host>`.
public struct PIIRedactor: Sendable {
    public let scanner: PIIScanner
    private var numbers: [PIIKind: [String: Int]] = [:]
    /// How many hits have been replaced so far.
    public private(set) var replacements = 0

    public init(scanner: PIIScanner) { self.scanner = scanner }

    public mutating func redact(_ text: String) -> String {
        let hits = scanner.scan(text)
        guard !hits.isEmpty else { return text }
        var out = ""
        var cursor = text.startIndex
        for hit in hits {
            out += text[cursor..<hit.range.lowerBound]
            out += placeholder(for: hit)
            cursor = hit.range.upperBound
        }
        out += text[cursor...]
        replacements += hits.count
        return out
    }

    private mutating func placeholder(for hit: PIIHit) -> String {
        switch hit.kind {
        case .homePath:
            let home = scanner.context.homeDirectory.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
            return hit.match == home ? "<home>" : "/Users/<user>"
        case .userName: return "<user>"
        case .hostName: return "<host>"
        case .privateKey: return "<private-key>"
        case .email: return numbered("email", hit)
        case .ipAddress: return numbered("ip", hit)
        case .macAddress: return numbered("mac", hit)
        case .phoneNumber: return numbered("phone", hit)
        case .cardNumber: return numbered("card", hit)
        case .secret: return numbered("secret", hit)
        case .watchedName: return numbered("name", hit)
        }
    }

    private mutating func numbered(_ label: String, _ hit: PIIHit) -> String {
        let key = hit.match.lowercased()
        var seen = numbers[hit.kind, default: [:]]
        let n = seen[key] ?? (seen.count + 1)
        seen[key] = n
        numbers[hit.kind] = seen
        return "<\(label)-\(n)>"
    }
}
