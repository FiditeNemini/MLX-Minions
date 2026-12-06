import Foundation
import MinionsCore

/// Tolerant re-reading of a tool call the backend's own parser rejected (tool-call-repair).
///
/// Small models often get the syntax slightly wrong: a doubled `</parameter>`, a missing
/// `</function>`, a trailing comma, a JSON call in a code fence. The text is re-read with
/// forgiving rules for the two forms local models use — Qwen's XML
/// (`<function=name><parameter=key>value</parameter></function>`) and JSON
/// (`{"name": …, "arguments": {…}}`) — and the result must then pass the tool's declared schema:
/// the tool exists, required arguments are present, no undeclared argument, no argument given
/// twice, and each value has its declared type. The schema is the gate; the repair only ever
/// fixes syntax, and a call that fails it is refused with a reason the model can act on.
///
/// The output is untrusted like any other call: tool handlers still validate their arguments.
public enum ToolCallRepair {
    /// The longest rejected text that is re-read. The MLX library keeps at most 32 KiB.
    public static let maxInputBytes = 256 * 1024

    public struct Repaired: Equatable, Sendable {
        public var name: String
        /// Canonical JSON (sorted keys).
        public var argumentsJSON: String
    }

    /// `reason` names tools and argument names only, never values: it is safe to log and is
    /// shown to the model so it can call again.
    public struct Failure: Error, Equatable, Sendable {
        public var reason: String
        public init(reason: String) { self.reason = reason }
    }

    public static func repair(_ raw: String, tools: [ToolSpec]) -> Result<Repaired, Failure> {
        guard raw.utf8.count <= maxInputBytes else {
            return .failure(Failure(reason: "the tool call is too long to repair"))
        }
        let parsed: Result<(String, [(String, Value)]), Failure>
        if let range = raw.range(of: "<function=") {
            parsed = parseXML(String(raw[range.upperBound...]))
        } else if let start = raw.firstIndex(of: "{") {
            parsed = parseJSON(String(raw[start...]))
        } else {
            return .failure(Failure(reason: "no tool call could be read"))
        }
        return parsed.flatMap { name, arguments in validate(name: name, arguments: arguments, tools: tools) }
    }

    // MARK: Values

    /// A value before the schema decides its type: XML values are text, JSON values are parsed.
    enum Value {
        case text(String)
        case json(Any)
    }

    // MARK: XML

    private static func parseXML(_ text: String) -> Result<(String, [(String, Value)]), Failure> {
        guard let close = text.firstIndex(of: ">") else {
            return .failure(Failure(reason: "no tool call could be read"))
        }
        let name = text[..<close].trimmingCharacters(in: .whitespacesAndNewlines)
        var body = Substring(text[text.index(after: close)...])
        if let end = body.range(of: "</function>") { body = body[..<end.lowerBound] }
        if let end = body.range(of: "</tool_call>") { body = body[..<end.lowerBound] }

        var arguments: [(String, Value)] = []
        var rest = body
        while let open = rest.range(of: "<parameter=") {
            let afterOpen = rest[open.upperBound...]
            guard let keyEnd = afterOpen.firstIndex(of: ">") else { break }
            let key = afterOpen[..<keyEnd].trimmingCharacters(in: .whitespacesAndNewlines)
            let valueStart = afterOpen.index(after: keyEnd)
            let tail = afterOpen[valueStart...]
            // The value ends at its closing tag, or at the next parameter when that tag is missing.
            let ends = [
                tail.range(of: "</parameter>")?.lowerBound, tail.range(of: "<parameter=")?.lowerBound,
            ]
            let valueEnd = ends.compactMap { $0 }.min() ?? tail.endIndex
            arguments.append((key, .text(trimOneNewline(String(tail[..<valueEnd])))))
            rest = tail[valueEnd...]
            // Any number of closing tags (the doubled `</parameter>` case) is skipped.
            while true {
                let trimmed = rest.drop(while: \.isWhitespace)
                guard trimmed.hasPrefix("</parameter>") else { break }
                rest = trimmed.dropFirst("</parameter>".count)
            }
        }
        return .success((name, arguments))
    }

    /// Qwen's format puts each value on its own lines: one newline on each side is framing.
    private static func trimOneNewline(_ value: String) -> String {
        var value = Substring(value)
        if value.hasPrefix("\n") { value = value.dropFirst() }
        if value.hasSuffix("\n") { value = value.dropLast() }
        return String(value)
    }

    // MARK: JSON

    private static func parseJSON(_ text: String) -> Result<(String, [(String, Value)]), Failure> {
        guard let object = lenientObject(text) else {
            return .failure(Failure(reason: "no tool call could be read"))
        }
        let function = (object["function"] as? [String: Any]) ?? object
        guard let name = function["name"] as? String else {
            return .failure(Failure(reason: "the tool call has no tool name"))
        }
        var raw = function["arguments"] ?? function["parameters"] ?? [String: Any]()
        if let string = raw as? String {
            guard let decoded = lenientObject(string) else {
                return .failure(Failure(reason: "the arguments of \(name) could not be read"))
            }
            raw = decoded
        }
        guard let dictionary = raw as? [String: Any] else {
            return .failure(Failure(reason: "the arguments of \(name) must be an object"))
        }
        return .success((name, dictionary.sorted { $0.key < $1.key }.map { ($0.key, .json($0.value)) }))
    }

    /// Parses a JSON object, first as is, then with trailing commas removed and brackets balanced.
    static func lenientObject(_ text: String) -> [String: Any]? {
        guard let start = text.firstIndex(of: "{") else { return nil }
        let candidate = String(text[start...])
        if let object = jsonObject(candidate) { return object }
        return jsonObject(balanced(candidate))
    }

    private static func jsonObject(_ text: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    /// One string-aware pass: drops commas before a closer, stops at the closer that ends the
    /// top-level object (so trailing braces and tags fall away), and closes whatever is left open.
    static func balanced(_ text: String) -> String {
        var out = ""
        var stack: [Character] = []
        var inString = false
        var escaped = false
        for character in text {
            if inString {
                out.append(character)
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                }
                continue
            }
            switch character {
            case "\"":
                inString = true
                out.append(character)
            case "{", "[":
                stack.append(character == "{" ? "}" : "]")
                out.append(character)
            case "}", "]":
                guard let expected = stack.last else { return out }
                dropTrailingComma(&out)
                // A mismatched closer: close the inner one instead.
                out.append(expected)
                stack.removeLast()
                if stack.isEmpty { return out }
            default:
                out.append(character)
            }
        }
        if inString { out.append("\"") }
        while let closer = stack.popLast() {
            dropTrailingComma(&out)
            out.append(closer)
        }
        return out
    }

    private static func dropTrailingComma(_ out: inout String) {
        let trimmed = out.reversed().drop(while: \.isWhitespace)
        if trimmed.first == "," { out = String(trimmed.dropFirst().reversed()) }
    }

    // MARK: Schema

    private static func validate(
        name: String,
        arguments: [(String, Value)],
        tools: [ToolSpec]
    ) -> Result<Repaired, Failure> {
        func fail(_ reason: String) -> Result<Repaired, Failure> { .failure(Failure(reason: reason)) }
        guard !name.isEmpty else { return fail("the tool call has no tool name") }
        guard let tool = tools.first(where: { $0.name == name }) else {
            return fail("there is no tool named \(safe(name))")
        }
        let schema = jsonObject(tool.parametersJSONSchema) ?? [:]
        let properties = schema["properties"] as? [String: Any]
        let required = schema["required"] as? [String] ?? []

        var output: [String: Any] = [:]
        for (key, value) in arguments {
            guard output[key] == nil else { return fail("\(name) was given the argument \(safe(key)) twice") }
            let declared = properties?[key] as? [String: Any]
            if properties != nil && declared == nil {
                return fail("\(name) has no argument \(safe(key))")
            }
            let type = declared.flatMap(declaredType)
            guard let typed = coerce(value, to: type) else {
                return fail("\(name)'s argument \(key) must be \(article(type ?? "value"))")
            }
            output[key] = typed
        }
        if let missing = required.first(where: { output[$0] == nil }) {
            return fail("\(name) needs the argument \(missing)")
        }
        guard
            let data = try? JSONSerialization.data(
                withJSONObject: output,
                options: [.sortedKeys, .withoutEscapingSlashes]
            ),
            let json = String(data: data, encoding: .utf8)
        else { return fail("the arguments of \(name) could not be written as JSON") }
        return .success(Repaired(name: name, argumentsJSON: json))
    }

    /// Model-chosen names go into the reason; keep them short and printable.
    private static func safe(_ text: String) -> String {
        let cleaned = text.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || "_-.".unicodeScalars.contains($0)
        }
        let string = String(String.UnicodeScalarView(cleaned.prefix(64)))
        return string.isEmpty ? "(unnamed)" : string
    }

    private static func article(_ type: String) -> String {
        ["integer", "object", "array"].contains(type) ? "an \(type)" : "a \(type)"
    }

    private static func declaredType(_ schema: [String: Any]) -> String? {
        if let type = schema["type"] as? String { return type }
        return (schema["type"] as? [String])?.first { $0 != "null" }
    }

    /// The declared type decides how text is read; JSON values are checked and normalised only
    /// where the reading is unambiguous ("3" for an integer, "true" for a boolean).
    static func coerce(_ value: Value, to type: String?) -> Any? {
        switch (value, type) {
        case (.text(let text), "string"): return text
        case (.text(let text), nil):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return parsedJSON(trimmed) ?? text
        case (.text(let text), let type?):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return parsedJSON(trimmed).flatMap { coerce(.json($0), to: type) }
        case (.json(let any), nil): return any
        case (.json(let any), "string"):
            return any as? String
        case (.json(let any), "integer"):
            if let number = any as? NSNumber, !isBool(number) {
                let double = number.doubleValue
                return double.rounded() == double && abs(double) < 1e15 ? Int(double) : nil
            }
            if let string = any as? String { return Int(string.trimmingCharacters(in: .whitespaces)) }
            return nil
        case (.json(let any), "number"):
            if let number = any as? NSNumber, !isBool(number) { return number }
            if let string = any as? String { return Double(string.trimmingCharacters(in: .whitespaces)) }
            return nil
        case (.json(let any), "boolean"):
            if let number = any as? NSNumber, isBool(number) { return number.boolValue }
            if let string = any as? String { return ["true": true, "false": false][string.lowercased()] }
            return nil
        case (.json(let any), "array"): return any as? [Any]
        case (.json(let any), "object"): return any as? [String: Any]
        case (.json(let any), _): return any
        }
    }

    private static func parsedJSON(_ text: String) -> Any? {
        try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
    }

    private static func isBool(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }
}
