import Darwin
import Foundation
import MinionsCore

// RT-012: read-only tools over the task's workspace folder. Each requires `workspaceRead`; the
// registry enforces that, and the paths are confined by `WorkspaceSandbox`. Our own tool names;
// Minions' workspace tools are the behavioural spec (limits, refusals, what is skipped).

public enum WorkspaceTools {
    public static var all: [any ToolHandler] {
        [ListFilesTool(), ReadFileTool(), SearchFilesTool(), ViewImageTool()]
    }

    /// Entries shown by `list_files`.
    static let maxListEntries = 500
    /// Largest slice `read_file` returns per call.
    static let maxReadBytes = 256 * 1024
    /// `search_files` limits.
    static let maxMatches = 200
    static let maxFilesScanned = 2000
    static let maxBytesPerFile = 1024 * 1024
    static let maxLineLength = 200
    static let maxQueryBytes = 1000
    static let maxDepth = 24

    fileprivate static func builtin(_ name: String) -> ToolSpec {
        guard let found = BuiltinTools.all.first(where: { $0.name == name }) else {
            preconditionFailure("BuiltinTools is missing \(name)")
        }
        return found
    }
}

struct ListFilesTool: ToolHandler {
    var spec: ToolSpec { WorkspaceTools.builtin("list_files") }

    private struct Args: Decodable { var path: String? }

    func call(argumentsJSON: String, context: ToolContext) async throws -> ToolOutcome {
        let args: Args
        switch WorkspaceSandbox.decode(
            Args.self,
            from: argumentsJSON,
            allowed: ["path"],
            usage: "Expected {\"path\": string?}."
        )
        {
        case .failure(let refusal): return .failure(refusal.text)
        case .success(let value): args = value
        }
        let resolved: WorkspaceSandbox.Resolved
        switch WorkspaceSandbox.resolve(args.path, in: context.workspace) {
        case .failure(let refusal): return .failure(refusal.text)
        case .success(let value): resolved = value
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory),
            isDirectory.boolValue
        else { return .failure("That path is a file; use read_file.") }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: resolved.path) else {
            return .failure("The folder could not be read.")
        }
        let lines: [String] = names.filter { !WorkspaceSandbox.isExcluded($0) }.sorted().map { name in
            var info = stat()
            guard lstat(resolved.path + "/" + name, &info) == 0 else { return name }
            switch info.st_mode & S_IFMT {
            case S_IFDIR: return name + "/"
            case S_IFLNK: return name + " [symlink]"
            default: return name
            }
        }
        if lines.isEmpty { return .result("(empty folder)") }
        var shown = Array(lines.prefix(WorkspaceTools.maxListEntries))
        if lines.count > shown.count { shown.append("… \(lines.count - shown.count) more") }
        return .result(shown.joined(separator: "\n"))
    }
}

struct ReadFileTool: ToolHandler {
    var spec: ToolSpec { WorkspaceTools.builtin("read_file") }

    private struct Args: Decodable {
        var path: String
        var offset: Int?
        var limit: Int?
    }

    func call(argumentsJSON: String, context: ToolContext) async throws -> ToolOutcome {
        let args: Args
        switch WorkspaceSandbox.decode(
            Args.self,
            from: argumentsJSON,
            allowed: ["path", "offset", "limit"],
            usage: "Expected {\"path\": string, \"offset\": integer?, \"limit\": integer?}."
        )
        {
        case .failure(let refusal): return .failure(refusal.text)
        case .success(let value): args = value
        }
        let offset = args.offset ?? 0
        let limit = args.limit ?? WorkspaceTools.maxReadBytes
        if offset < 0 { return .failure("offset must not be negative.") }
        if limit < 1 { return .failure("limit must be at least 1.") }
        let count = min(limit, WorkspaceTools.maxReadBytes)
        let resolved: WorkspaceSandbox.Resolved
        switch WorkspaceSandbox.resolve(args.path, in: context.workspace) {
        case .failure(let refusal): return .failure(refusal.text)
        case .success(let value): resolved = value
        }
        let handle: FileHandle
        let size: UInt64
        switch WorkspaceSandbox.openRegular(resolved.path) {
        case .failure(let refusal): return .failure(refusal.text)
        case .success(let opened): (handle, size) = opened
        }
        if size == 0 { return .result("(empty file)") }
        guard UInt64(offset) < size else {
            return .failure("offset \(offset) is past the end of the file (\(size) bytes).")
        }
        guard let data = WorkspaceSandbox.read(handle, offset: UInt64(offset), count: count) else {
            return .failure("The file could not be read.")
        }
        let reachesEnd = UInt64(offset + data.count) >= size
        guard
            let decoded = WorkspaceSandbox.decodeUTF8(data, trimStart: offset > 0, trimEnd: !reachesEnd)
        else {
            return .failure("\(resolved.display) is not a UTF-8 text file (binary files are not supported).")
        }
        let end = offset + decoded.used
        if UInt64(end) >= size { return .result(decoded.text) }
        let note =
            "[truncated: showed bytes \(offset + decoded.skipped)-\(end) of \(size). "
            + "Call read_file again with offset=\(end) to continue.]"
        return .result(decoded.text + (decoded.text.hasSuffix("\n") ? "" : "\n") + note)
    }
}

struct SearchFilesTool: ToolHandler {
    var spec: ToolSpec { WorkspaceTools.builtin("search_files") }

    private struct Args: Decodable {
        var query: String
        var path: String?
    }

    private struct State {
        var matches: [String] = []
        var filesScanned = 0
        var hitMatchCap = false
        var hitFileCap = false
        var done: Bool { hitMatchCap || hitFileCap }
    }

    func call(argumentsJSON: String, context: ToolContext) async throws -> ToolOutcome {
        let args: Args
        switch WorkspaceSandbox.decode(
            Args.self,
            from: argumentsJSON,
            allowed: ["query", "path"],
            usage: "Expected {\"query\": string, \"path\": string?}."
        )
        {
        case .failure(let refusal): return .failure(refusal.text)
        case .success(let value): args = value
        }
        if args.query.isEmpty { return .failure("The query must not be empty.") }
        if args.query.contains("\0") { return .failure("The query contains an invalid character.") }
        if args.query.utf8.count > WorkspaceTools.maxQueryBytes {
            return .failure("The query is longer than \(WorkspaceTools.maxQueryBytes) bytes.")
        }
        let resolved: WorkspaceSandbox.Resolved
        switch WorkspaceSandbox.resolve(args.path, in: context.workspace) {
        case .failure(let refusal): return .failure(refusal.text)
        case .success(let value): resolved = value
        }
        var info = stat()
        guard stat(resolved.path, &info) == 0 else { return .failure("The path could not be read.") }
        var state = State()
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            walk(resolved.path, relative: resolved.relative, depth: 0, query: args.query, state: &state)
        case S_IFREG:
            scan(resolved.path, relative: resolved.relative, query: args.query, state: &state)
        default: return .failure("Only regular files can be searched.")
        }
        if state.matches.isEmpty { return .result("No matches in \(state.filesScanned) files.") }
        var lines = state.matches
        if state.hitMatchCap { lines.append("[stopped after \(WorkspaceTools.maxMatches) matches]") }
        if state.hitFileCap {
            lines.append("[stopped after scanning \(WorkspaceTools.maxFilesScanned) files; narrow the path]")
        }
        return .result(lines.joined(separator: "\n"))
    }

    private func walk(_ dir: String, relative: [String], depth: Int, query: String, state: inout State) {
        guard depth <= WorkspaceTools.maxDepth,
            let names = try? FileManager.default.contentsOfDirectory(atPath: dir)
        else { return }
        for name in names.sorted() where !WorkspaceSandbox.isExcluded(name) {
            if state.done { return }
            let path = dir + "/" + name
            var info = stat()
            // lstat: a symlink is never followed, so walking cannot reach outside the root.
            guard lstat(path, &info) == 0 else { continue }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                walk(path, relative: relative + [name], depth: depth + 1, query: query, state: &state)
            case S_IFREG:
                scan(path, relative: relative + [name], query: query, state: &state)
            default: continue
            }
        }
    }

    private func scan(_ path: String, relative: [String], query: String, state: inout State) {
        if state.filesScanned >= WorkspaceTools.maxFilesScanned {
            state.hitFileCap = true
            return
        }
        state.filesScanned += 1
        guard case .success(let opened) = WorkspaceSandbox.openRegular(path),
            let data = WorkspaceSandbox.read(opened.handle, offset: 0, count: WorkspaceTools.maxBytesPerFile),
            let decoded = WorkspaceSandbox.decodeUTF8(
                data,
                trimStart: false,
                trimEnd: UInt64(data.count) < opened.size
            )
        else { return }
        let shownPath = relative.joined(separator: "/")
        var number = 0
        for line in decoded.text.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline }) {
            number += 1
            guard line.range(of: query, options: [.caseInsensitive, .literal]) != nil else { continue }
            if state.matches.count >= WorkspaceTools.maxMatches {
                state.hitMatchCap = true
                return
            }
            var text = String(line.prefix(WorkspaceTools.maxLineLength))
            if line.count > WorkspaceTools.maxLineLength { text += "…" }
            state.matches.append("\(shownPath):\(number): \(text)")
        }
    }
}

/// rt-006 (D-076): the agent looks at an image in its workspace. The file is confined like
/// `read_file`, passes `ImageIntake` (sanitised PNG, size-capped), and reaches the model in a
/// user message after this turn's tool results.
struct ViewImageTool: ToolHandler {
    var spec: ToolSpec { WorkspaceTools.builtin("view_image") }

    private struct Args: Decodable {
        var path: String
        var page: Int?
    }

    func call(argumentsJSON: String, context: ToolContext) async throws -> ToolOutcome {
        let args: Args
        switch WorkspaceSandbox.decode(
            Args.self,
            from: argumentsJSON,
            allowed: ["path", "page"],
            usage: "Expected {\"path\": string, \"page\": integer ≥ 1 (PDFs only)?}."
        ) {
        case .failure(let refusal): return .failure(refusal.text)
        case .success(let value): args = value
        }
        let resolved: WorkspaceSandbox.Resolved
        switch WorkspaceSandbox.resolve(args.path, in: context.workspace) {
        case .failure(let refusal): return .failure(refusal.text)
        case .success(let value): resolved = value
        }
        let handle: FileHandle
        let size: UInt64
        switch WorkspaceSandbox.openRegular(resolved.path) {
        case .failure(let refusal): return .failure(refusal.text)
        case .success(let opened): (handle, size) = opened
        }
        guard size > 0, size <= UInt64(ImageIntake.maxInputBytes),
            let data = WorkspaceSandbox.read(handle, offset: 0, count: Int(size))
        else { return .failure("The image is empty or larger than \(ImageIntake.maxInputBytes >> 20) MB.") }
        do {
            if ImageIntake.looksLikePDF(data) {
                let number = args.page ?? 1
                let page = try ImageIntake.intakePDF(
                    data,
                    page: number,
                    source: "view_image: \(args.path) page \(number)",
                    into: ImageIntake.defaultFolder
                )
                return .image(
                    text:
                        "Opened \(args.path) page \(number) of \(page.pageCount) (\(page.image.width)×\(page.image.height)). You will see it next turn.",
                    page.image
                )
            }
            if args.page != nil { return .failure("page is for PDFs; \(args.path) is not a PDF.") }
            let image = try ImageIntake.intake(
                data,
                source: "view_image: \(args.path)",
                into: ImageIntake.defaultFolder
            )
            return .image(
                text: "Opened \(args.path) (\(image.width)×\(image.height)). You will see it next turn.",
                image
            )
        } catch let problem as ImageIntake.Problem {
            return .failure(problem.errorDescription ?? "That file isn't an image.")
        }
    }
}
