import Foundation
import MinionsCore

/// `toolset/toolset.json`, written by the Toolsmith in its sandbox (toolsets, D-043): what a
/// toolset offers. Each tool is a command run inside the toolset's sandbox image, given its JSON
/// arguments on standard input; the image's MCP server lists and calls them. Read strictly, like a
/// theme file: unknown keys, bad names and oversize parts are refused with the reason.
public struct ToolsetManifest: Equatable, Sendable {
    public struct Tool: Equatable, Sendable {
        public var name: String
        public var description: String
        /// Canonical JSON of a JSON-schema object (`"type": "object"`).
        public var inputSchemaJSON: String
        /// argv, run in the toolset's folder; the first item is the program.
        public var command: [String]
    }

    public var name: String
    public var version: String
    public var description: String
    public var tools: [Tool]

    public static let maxBytes = 64 * 1024
    public static let maxTools = 32

    public struct Problem: Error, Equatable, Sendable, LocalizedError {
        public var message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    /// A toolset's name: 1–40 lower-case letters, digits or dashes (also its image tag's name).
    public static func isValidName(_ name: String) -> Bool { ThemeLikeID.valid(name) }

    /// The name a tool has for agents: `<toolset>__<tool>` (at most 64 characters).
    public func agentToolName(_ tool: Tool) -> String {
        name.replacingOccurrences(of: "-", with: "_") + "__" + tool.name
    }

    public static func decode(_ data: Data) throws(Problem) -> ToolsetManifest {
        guard data.count <= maxBytes else { throw Problem("toolset.json is over 64 KiB") }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw Problem("toolset.json must be one JSON object")
        }
        try only(root, ["name", "version", "description", "tools"], "toolset.json")
        guard let name = root["name"] as? String, ThemeLikeID.valid(name) else {
            throw Problem("\"name\" must be 1–40 lower-case letters, digits or dashes")
        }
        guard let version = root["version"] as? String, (1...20).contains(version.count),
            version.allSatisfy({ $0.isNumber || $0 == "." })
        else { throw Problem("\"version\" must be like 1.0.0") }
        guard let description = root["description"] as? String, (1...500).contains(description.count) else {
            throw Problem("\"description\" must be 1–500 characters")
        }
        guard let rawTools = root["tools"] as? [Any], (1...maxTools).contains(rawTools.count) else {
            throw Problem("\"tools\" must list 1–\(maxTools) tools")
        }
        var tools: [Tool] = []
        for (n, any) in rawTools.enumerated() {
            let place = "tools[\(n)]"
            guard let t = any as? [String: Any] else { throw Problem("\(place) must be an object") }
            try only(t, ["name", "description", "inputSchema", "command"], place)
            guard let toolName = t["name"] as? String, (1...30).contains(toolName.count),
                toolName.unicodeScalars.allSatisfy({
                    ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "_"
                })
            else { throw Problem("\(place).name must be 1–30 lower-case letters, digits or underscores") }
            guard !tools.contains(where: { $0.name == toolName }) else {
                throw Problem("two tools are called \(toolName)")
            }
            guard let text = t["description"] as? String, (1...1000).contains(text.count) else {
                throw Problem("\(place).description must be 1–1000 characters")
            }
            guard let schema = t["inputSchema"] as? [String: Any], schema["type"] as? String == "object",
                let schemaData = try? JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys]),
                schemaData.count <= 8192
            else {
                throw Problem("\(place).inputSchema must be a JSON schema object with \"type\": \"object\"")
            }
            guard let command = t["command"] as? [String], (1...32).contains(command.count),
                command.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 1024 && !$0.contains("\0") })
            else { throw Problem("\(place).command must be a list of 1–32 non-empty strings") }
            tools.append(
                Tool(
                    name: toolName,
                    description: text,
                    inputSchemaJSON: String(decoding: schemaData, as: UTF8.self),
                    command: command
                )
            )
        }
        return ToolsetManifest(name: name, version: version, description: description, tools: tools)
    }

    private static func only(_ dict: [String: Any], _ keys: Set<String>, _ place: String) throws(Problem) {
        if let unknown = dict.keys.sorted().first(where: { !keys.contains($0) }) {
            throw Problem("\(place) has an unknown key \"\(unknown)\"")
        }
    }
}

/// The id rule shared with theme ids: lower-case letters, digits and dashes, 1–40.
enum ThemeLikeID {
    static func valid(_ value: String) -> Bool {
        (1...40).contains(value.count) && !value.hasPrefix("-") && !value.hasSuffix("-")
            && value.unicodeScalars.allSatisfy {
                ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-"
            }
    }
}
