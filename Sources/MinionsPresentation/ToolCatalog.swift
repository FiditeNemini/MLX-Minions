import Foundation
import MinionsCore
import MinionsEngine

/// Toolsets ▸ Tools (UAT 24 Nov): every tool an agent can call, grouped by the grant that turns
/// it on (the composer's chips), with its arguments read from its JSON schema and where it runs.
/// Built-in tools are compiled into the app: their description and schema are the whole contract.
/// Published toolsets add their tools, which run in the toolset's own sandbox image.
public struct ToolCatalog: Sendable {
    public enum Place: Sendable, Equatable {
        /// The app runs it and checks the grant (files, web, messages, delegation, artifacts).
        case thisMac
        /// It acts inside the task's offline sandbox.
        case taskSandbox
        /// An approved toolset's tool: its command runs in the toolset's sandbox image.
        case toolsetSandbox

        public var title: String {
            switch self {
            case .thisMac: "On this Mac, by MLX-Minions"
            case .taskSandbox: "In the task's offline sandbox"
            case .toolsetSandbox: "In the toolset's offline sandbox"
            }
        }
    }

    public struct Argument: Sendable, Equatable, Identifiable {
        public var name: String
        public var type: String
        public var required: Bool
        /// The schema's description and limits, in words.
        public var detail: String
        public var id: String { name }
    }

    public struct Entry: Sendable, Identifiable {
        public var spec: ToolSpec
        public var grant: String
        public var runsIn: Place
        /// The toolset this tool came from (nil: built in).
        public var toolset: ToolsetRecord?
        public var arguments: [Argument]

        public init(spec: ToolSpec, grant: String, runsIn: Place, toolset: ToolsetRecord?) {
            self.spec = spec
            self.grant = grant
            self.runsIn = runsIn
            self.toolset = toolset
            self.arguments = ToolCatalog.arguments(spec.parametersJSONSchema)
        }

        public var id: String { (toolset.map { "\($0.name)/" } ?? "") + spec.name }
        public var name: String { spec.name }
        /// The schema, indented, for reading.
        public var prettySchema: String {
            guard let data = spec.parametersJSONSchema.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: data),
                let pretty = try? JSONSerialization.data(
                    withJSONObject: object,
                    options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                )
            else { return spec.parametersJSONSchema }
            return String(decoding: pretty, as: UTF8.self)
        }
    }

    public struct Group: Sendable, Identifiable {
        public var title: String
        public var symbol: String
        public var entries: [Entry]
        public var id: String { title }
    }

    public static let alwaysAvailable = "Always Available"

    public private(set) var groups: [Group]

    public init(toolsets: [ToolsetRecord], builtIn: [ToolSpec] = BuiltinTools.all) {
        var groups: [Group] = []
        let always = builtIn.filter { $0.requires == nil }
        if !always.isEmpty {
            groups.append(
                Group(
                    title: Self.alwaysAvailable,
                    symbol: "checkmark.circle",
                    entries: always.map {
                        Entry(spec: $0, grant: Self.alwaysAvailable, runsIn: .thisMac, toolset: nil)
                    }
                )
            )
        }
        for chip in GrantChip.allCases {
            let specs = builtIn.filter { spec in spec.requires.map { chip.capabilities.contains($0) } ?? false
            }
            guard !specs.isEmpty else { continue }
            groups.append(
                Group(
                    title: chip.title,
                    symbol: chip.symbol,
                    entries: specs.map { spec in
                        Entry(
                            spec: spec,
                            grant: chip.title,
                            runsIn: spec.requires == .sandbox && spec.name != "propose_toolset"
                                ? .taskSandbox : .thisMac,
                            toolset: nil
                        )
                    }
                )
            )
        }
        for record in toolsets where record.state == .published {
            guard let manifest = record.manifest else { continue }
            let title = "Toolset: \(record.name) \(record.version)"
            groups.append(
                Group(
                    title: title,
                    symbol: "shippingbox.fill",
                    entries: manifest.tools.map { tool in
                        Entry(
                            spec: ToolSpec(
                                name: tool.name,
                                description: tool.description,
                                parametersJSONSchema: tool.inputSchemaJSON,
                                requires: .sandbox
                            ),
                            grant: "Sandbox, and an agent that lists \(record.name)",
                            runsIn: .toolsetSandbox,
                            toolset: record
                        )
                    }
                )
            )
        }
        self.groups = groups
    }

    // MARK: - Schema → rows

    /// The schema's properties in the order they are written, with their limits in words.
    static func arguments(_ schemaJSON: String) -> [Argument] {
        guard let data = schemaJSON.data(using: .utf8),
            let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let properties = root["properties"] as? [String: Any]
        else { return [] }
        let required = Set(root["required"] as? [String] ?? [])
        var order = JSONKeyOrder.keys(ofMember: "properties", in: schemaJSON)
        for key in properties.keys.sorted() where !order.contains(key) { order.append(key) }
        return order.compactMap { name in
            guard let property = properties[name] as? [String: Any] else { return nil }
            return Argument(
                name: name,
                type: typeName(property),
                required: required.contains(name),
                detail: detail(property)
            )
        }
    }

    static func typeName(_ property: [String: Any]) -> String {
        if let type = property["type"] as? String {
            if type == "array", let items = property["items"] as? [String: Any],
                let inner = items["type"] as? String
            {
                return "array of \(inner)"
            }
            return type
        }
        if let types = property["type"] as? [String] { return types.joined(separator: " or ") }
        if property["enum"] != nil { return "choice" }
        return "any"
    }

    static func detail(_ property: [String: Any]) -> String {
        var parts: [String] = []
        if let text = property["description"] as? String, !text.isEmpty { parts.append(text) }
        if let values = property["enum"] as? [Any] {
            parts.append("One of: " + values.map { "\($0)" }.joined(separator: ", ") + ".")
        }
        if let n = property["minimum"] as? NSNumber { parts.append("At least \(n).") }
        if let n = property["maximum"] as? NSNumber { parts.append("At most \(n).") }
        if let n = property["minLength"] as? NSNumber { parts.append("At least \(n) characters.") }
        if let n = property["maxLength"] as? NSNumber { parts.append("At most \(n) characters.") }
        if let n = property["maxItems"] as? NSNumber { parts.append("At most \(n) items.") }
        if let value = property["default"] { parts.append("Default: \(value).") }
        return parts.isEmpty ? "–" : parts.joined(separator: " ")
    }
}

/// The keys of one object member of a JSON document's root, in written order (Foundation's
/// parser forgets the order). Strings and nesting are honoured; anything odd gives no keys.
enum JSONKeyOrder {
    static func keys(ofMember member: String, in json: String) -> [String] {
        let chars = Array(json.unicodeScalars)
        var i = 0
        var depth = 0
        var keys: [String] = []
        var inTarget = false
        var targetDepth = -1
        var expectKey = false
        var lastString: String?

        func readString() -> String? {
            // chars[i] is the opening quote.
            var out = String.UnicodeScalarView()
            i += 1
            while i < chars.count {
                let c = chars[i]
                if c == "\\" {
                    i += 1
                    if i < chars.count { out.append(chars[i]) }
                } else if c == "\"" {
                    return String(out)
                } else {
                    out.append(c)
                }
                i += 1
            }
            return nil
        }

        while i < chars.count {
            let c = chars[i]
            switch c {
            case "\"":
                guard let text = readString() else { return [] }
                if inTarget, depth == targetDepth, expectKey {
                    keys.append(text)
                    expectKey = false
                }
                lastString = text
            case "{":
                depth += 1
                if !inTarget, depth == 2, lastString == member {
                    inTarget = true
                    targetDepth = 2
                    expectKey = true
                }
                lastString = nil
            case "}":
                if inTarget, depth == targetDepth { return keys }
                depth -= 1
            case "[":
                depth += 1
            case "]":
                depth -= 1
            case ",":
                if inTarget, depth == targetDepth { expectKey = true }
            case ":":
                break
            default:
                break
            }
            i += 1
        }
        return keys
    }
}
