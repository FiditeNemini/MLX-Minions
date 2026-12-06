import Foundation
import MinionsCore

// p8-skills (RT-018, BL-004, D-047): a skill is instructions plus static text resources, and
// nothing else (EXT-005). Installing one gains no code execution and no capability: an agent that
// is assigned a skill gets its text in the system prompt and may read its resources, and that is
// all. Grants stay with the task and the agent (security by grant, not by prompt).

/// A skill's content, as the user writes, imports or the wizard drafts it.
public struct SkillDraft: Codable, Hashable, Sendable {
    /// The identity: lower-case letters, digits and dashes (`Skill.isValidName`).
    public var name: String
    /// One or two sentences: what it is for and when it applies.
    public var description: String
    /// Markdown guidance, in second person.
    public var instructions: String
    /// Static text files by relative path (templates, checklists, examples). Never run.
    public var resources: [String: String]

    public init(name: String, description: String, instructions: String, resources: [String: String] = [:]) {
        self.name = name
        self.description = description
        self.instructions = instructions
        self.resources = resources
    }

    /// Trimmed copy: what the store keeps.
    public var normalised: SkillDraft {
        SkillDraft(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            description: description.trimmingCharacters(in: .whitespacesAndNewlines),
            instructions: instructions.trimmingCharacters(in: .whitespacesAndNewlines),
            resources: resources
        )
    }

    /// What's wrong with it, worded for the user; empty when it can be saved.
    public var problems: [String] {
        let draft = normalised
        var out: [String] = []
        if draft.name.isEmpty {
            out.append("Give the skill a name.")
        } else if !Skill.isValidName(draft.name) {
            out.append("A skill name is lower-case letters, digits and single dashes, at most 64 characters.")
        }
        if draft.description.isEmpty {
            out.append("Say what the skill is for.")
        } else if draft.description.utf8.count > Skill.maxDescriptionBytes {
            out.append("The description is over \(Skill.maxDescriptionBytes) bytes.")
        }
        if draft.instructions.isEmpty {
            out.append("Write the skill's instructions.")
        } else if draft.instructions.utf8.count > Skill.maxInstructionsBytes {
            out.append("The instructions are over \(Skill.maxInstructionsBytes / 1024) KiB.")
        }
        if draft.resources.count > Skill.maxResources {
            out.append("A skill holds at most \(Skill.maxResources) resource files.")
        }
        var total = 0
        for (path, text) in draft.resources.sorted(by: { $0.key < $1.key }) {
            if !Skill.isValidResourcePath(path) {
                out.append("The resource path \(path.prefix(80)) isn't a plain relative path.")
            }
            if text.utf8.count > Skill.maxResourceBytes {
                out.append("The resource \(path.prefix(80)) is over \(Skill.maxResourceBytes / 1024) KiB.")
            }
            if text.contains("\0") { out.append("The resource \(path.prefix(80)) isn't text.") }
            total += text.utf8.count
        }
        if total > Skill.maxTotalResourceBytes {
            out.append("The resources are over \(Skill.maxTotalResourceBytes / 1024) KiB together.")
        }
        return out
    }
}

/// One version of a skill. Versions are history: a save that changes anything makes the next one.
public struct Skill: Codable, Hashable, Identifiable, Sendable {
    public var name: String
    public var version: Int
    public var description: String
    public var instructions: String
    public var resources: [String: String]
    /// When this version was saved.
    public var createdAt: Date

    public var id: String { "\(name)@\(version)" }

    public init(_ draft: SkillDraft, version: Int, createdAt: Date = Date()) {
        name = draft.name
        self.version = version
        description = draft.description
        instructions = draft.instructions
        resources = draft.resources
        self.createdAt = createdAt
    }

    public var draft: SkillDraft {
        SkillDraft(name: name, description: description, instructions: instructions, resources: resources)
    }

    public static let maxNameLength = 64
    public static let maxDescriptionBytes = 1024
    /// Each skill's instructions go into the system prompt of a small local model: keep them short.
    public static let maxInstructionsBytes = 16 * 1024
    public static let maxResources = 20
    public static let maxResourceBytes = 64 * 1024
    public static let maxTotalResourceBytes = 256 * 1024
    /// Skills one agent may hold.
    public static let maxPerAgent = 8

    public static func isValidName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= maxNameLength, !name.hasPrefix("-"), !name.hasSuffix("-"),
            !name.contains("--")
        else { return false }
        return name.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-"
        }
    }

    /// Relative, at most four folders deep, each part letters, digits, `.`, `_` or `-` and not
    /// starting with a dot; never `SKILL.md` itself.
    public static func isValidResourcePath(_ path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count <= 200, path != SkillFolder.manifestName else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= 5 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && !part.hasPrefix(".")
                && part.unicodeScalars.allSatisfy {
                    CharacterSet.alphanumerics.contains($0) && $0.isASCII || "._-".unicodeScalars.contains($0)
                }
        }
    }
}

public enum SkillError: Error, Equatable, LocalizedError {
    case invalid(String)
    case notFound(String)
    /// Agents still assigned the skill, by name.
    case inUse(skill: String, agents: [String])

    public var errorDescription: String? {
        switch self {
        case .invalid(let why): why
        case .notFound(let name): "There is no skill called \(name)."
        case .inUse(let skill, let agents):
            "\(skill) is assigned to \(agents.joined(separator: ", ")). Remove it from those agents first."
        }
    }
}

public protocol SkillStore: Sendable {
    /// The current version of every skill, by name.
    func skills() async throws -> [Skill]
    /// The current version.
    func skill(name: String) async throws -> Skill?
    /// Every version, newest first.
    func versions(name: String) async throws -> [Skill]
    /// Validates and stores: the first save is version 1; a save that changes nothing returns the
    /// current version; any change makes the next version.
    @discardableResult func save(_ draft: SkillDraft) async throws -> Skill
    /// Removes the skill (its versions stay as history). Refused while an agent is assigned it.
    func delete(name: String) async throws
}

// MARK: - Runtime

extension Skill {
    /// The system-prompt section for an agent's skills: guidance the user chose, in the order the
    /// agent lists them. Empty for none.
    public static func promptSection(_ skills: [Skill]) -> String {
        guard !skills.isEmpty else { return "" }
        var out =
            "## Your skills\nThe user gave you these skills. Whenever a skill applies to the task, follow its instructions exactly, including in your final answer."
        for skill in skills {
            out +=
                "\n\n### Skill: \(skill.name)\nWhen it applies: \(skill.description)\n\n\(skill.instructions)"
            if !skill.resources.isEmpty {
                out +=
                    "\n\nResource files (read one with read_skill_resource): "
                    + skill.resources.keys.sorted().joined(separator: ", ")
            }
        }
        return out
    }

    /// For the task log (CHK-001): which skill versions a run used.
    public static func versionsLine(_ skills: [Skill]) -> String {
        "Skills: " + skills.map { "\($0.name) v\($0.version)" }.joined(separator: ", ")
    }
}

/// `read_skill_resource`: reads a resource of one of the agent's skills, as resolved when the
/// run started. Offered only when one of them has resources; no grant, since it reaches nothing
/// but text the user put in the skill.
public struct SkillResourceTool: ToolHandler {
    public static let name = "read_skill_resource"
    /// Characters returned per call.
    public static let pageCharacters = 24_000

    public init() {}

    public var spec: ToolSpec {
        ToolSpec(
            name: Self.name,
            description:
                "Read a resource file of one of your skills (listed under Skills in your instructions). Returns up to 24,000 characters from offset.",
            parametersJSONSchema:
                #"{"type":"object","properties":{"skill":{"type":"string"},"path":{"type":"string"},"offset":{"type":"integer","minimum":0,"description":"Character offset (default 0)"}},"required":["skill","path"],"additionalProperties":false}"#,
            requires: nil
        )
    }

    private struct Args: Decodable {
        var skill: String
        var path: String
        var offset: Int?
    }

    public func call(argumentsJSON: String, context: ToolContext) async throws -> ToolOutcome {
        guard let args = try? JSONDecoder().decode(Args.self, from: Data(argumentsJSON.utf8)) else {
            return .failure("Expected {\"skill\": string, \"path\": string, \"offset\"?: integer}.")
        }
        let wanted = args.skill.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let skill = context.skills.first(where: { $0.name == wanted }) else {
            let names = context.skills.map(\.name).joined(separator: ", ")
            return .failure("You have no skill called \(args.skill.prefix(64)). Your skills: \(names).")
        }
        let path = args.path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let text = skill.resources[path] else {
            let paths = skill.resources.keys.sorted().joined(separator: ", ")
            return .failure("\(skill.name) has no resource \(path.prefix(200)). Its resources: \(paths).")
        }
        let offset = max(0, args.offset ?? 0)
        guard offset <= text.count else {
            return .failure("The offset is past the end (\(text.count) characters).")
        }
        let start = text.index(text.startIndex, offsetBy: offset)
        let end = text.index(start, offsetBy: Self.pageCharacters, limitedBy: text.endIndex) ?? text.endIndex
        var page = String(text[start..<end])
        if end < text.endIndex {
            page +=
                "\n[\(text.count - offset - page.count) more characters: call again with offset \(offset + page.count)]"
        }
        return .result(page)
    }
}

/// Offers `read_skill_resource` to a run whose skills have resources.
public struct SkillResourceProvider: ToolProvider {
    public init() {}

    public func handlers(for context: ToolContext) -> [any ToolHandler] {
        context.skills.contains { !$0.resources.isEmpty } ? [SkillResourceTool()] : []
    }
}

// MARK: - Folders

/// A skill on disk, in the common `SKILL.md` layout: YAML front matter with `name` and
/// `description`, the instructions as the body, and any other text files as resources. Importing
/// reads text only; nothing in the folder is ever run.
public enum SkillFolder {
    public static let manifestName = "SKILL.md"
    /// Largest folder read before giving up (files, bytes).
    public static let maxFilesRead = 64
    public static let maxBytesRead = 1024 * 1024

    /// Builds a draft from a folder's files (relative path → bytes). Hidden files (`.DS_Store`,
    /// `.git/…`) are skipped; anything else that isn't UTF-8 text is refused.
    public static func parse(files: [String: Data]) throws(SkillError) -> SkillDraft {
        guard let manifest = files[manifestName], let text = String(data: manifest, encoding: .utf8) else {
            throw .invalid("The folder has no SKILL.md.")
        }
        let (fields, body) = try frontMatter(text)
        var resources: [String: String] = [:]
        for (path, data) in files where path != manifestName {
            if path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { continue }
            guard let content = String(data: data, encoding: .utf8), !content.contains("\0") else {
                throw .invalid("\(path.prefix(200)) isn't a text file; a skill holds text only.")
            }
            resources[path] = content
        }
        let draft = SkillDraft(
            name: fields["name"] ?? "",
            description: fields["description"] ?? "",
            instructions: body,
            resources: resources
        ).normalised
        if let problem = draft.problems.first { throw .invalid(problem) }
        return draft
    }

    /// The folder's files for a skill.
    public static func render(_ draft: SkillDraft) -> [String: Data] {
        var files = draft.resources.mapValues { Data($0.utf8) }
        let manifest = """
            ---
            name: \(draft.name)
            description: \(quoted(draft.description))
            ---

            \(draft.instructions)

            """
        files[manifestName] = Data(manifest.utf8)
        return files
    }

    /// Reads a folder (bounded), then parses it.
    public static func read(_ folder: URL) throws -> SkillDraft {
        let root = folder.standardizedFileURL
        guard
            let walker = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            )
        else { throw SkillError.invalid("The folder can't be read.") }
        var files: [String: Data] = [:]
        var bytes = 0
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        for case let url as URL in walker {
            let values = try url.resourceValues(forKeys: [
                .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
            ])
            if values.isSymbolicLink == true {
                throw SkillError.invalid(
                    "\(url.lastPathComponent) is a link; a skill folder holds plain files only."
                )
            }
            guard values.isRegularFile == true else { continue }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(prefix) else { continue }
            bytes += values.fileSize ?? 0
            guard files.count < maxFilesRead, bytes <= maxBytesRead else {
                throw SkillError.invalid(
                    "The folder is too big for a skill (over \(maxFilesRead) files or 1 MiB)."
                )
            }
            files[String(path.dropFirst(prefix.count))] = try Data(contentsOf: url)
        }
        return try parse(files: files)
    }

    /// Writes a new folder `<parent>/<name>`; refuses one that already exists.
    @discardableResult
    public static func write(_ draft: SkillDraft, into parent: URL) throws -> URL {
        let folder = parent.appendingPathComponent(draft.name, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: folder.path) else {
            throw SkillError.invalid("\(folder.lastPathComponent) already exists there.")
        }
        for (path, data) in render(draft) {
            guard path == manifestName || Skill.isValidResourcePath(path) else { continue }
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .withoutOverwriting)
        }
        return folder
    }

    // MARK: Front matter

    static func frontMatter(_ text: String) throws(SkillError) -> (fields: [String: String], body: String) {
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if lines.first?.hasPrefix("\u{FEFF}") == true { lines[0].removeFirst() }
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
            let close = lines.dropFirst().firstIndex(where: {
                $0.trimmingCharacters(in: .whitespaces) == "---"
            })
        else { throw .invalid("SKILL.md must start with front matter (--- name: … description: … ---).") }
        var fields: [String: String] = [:]
        for line in lines[1..<close] {
            // Only top-level `key: value` lines; nested or list lines belong to keys we don't use.
            guard let colon = line.firstIndex(of: ":"), !line.hasPrefix(" "), !line.hasPrefix("\t") else {
                continue
            }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            fields[key] = unquoted(value)
        }
        let body = lines[(close + 1)...].joined(separator: "\n")
        return (fields, body)
    }

    static func unquoted(_ value: String) -> String {
        if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
            var out = ""
            var escaping = false
            for ch in value.dropFirst().dropLast() {
                if escaping {
                    out.append(ch == "n" ? "\n" : ch)
                    escaping = false
                } else if ch == "\\" {
                    escaping = true
                } else {
                    out.append(ch)
                }
            }
            return out
        }
        if value.count >= 2, value.hasPrefix("'"), value.hasSuffix("'") {
            return String(value.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        return value
    }

    static func quoted(_ value: String) -> String {
        let escaped =
            value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "\"\(escaped)\""
    }
}
