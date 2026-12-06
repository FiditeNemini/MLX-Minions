import Foundation
import MinionsCore

// xcode-acp step 2 (D-109): `propose_write` and `propose_edit` stage changes to the task's
// workspace files in its workspace copy (the record reviewed apply works from, ST-002). They
// never write to the folder: the user approves each file, in the app (Review Changes) or in an
// editor over ACP. The first proposal takes the copy (a bounded text snapshot of the folder).

public enum EditTools {
    public static func all(stores: EngineStores) -> [any ToolHandler] {
        [ProposeWriteTool(stores: stores), ProposeEditTool(stores: stores)]
    }

    static func spec(_ name: String) -> ToolSpec {
        guard let found = BuiltinTools.all.first(where: { $0.name == name }) else {
            preconditionFailure("BuiltinTools is missing \(name)")
        }
        return found
    }

    /// A workspace-relative path as the copy keys it ("./a/b" → "a/b"), or nil when it may not be
    /// part of a change.
    static func normalised(_ path: String) -> String? {
        var path = path.trimmingCharacters(in: .whitespaces)
        while path.hasPrefix("./") { path.removeFirst(2) }
        return WorkspaceCopy.isAllowed(path) ? path : nil
    }

    /// Stages `transform`'s result as `path`'s proposed content. `transform` gets the content as
    /// proposed so far (nil for a file that doesn't exist) and returns the new content, or throws
    /// a refusal the model can act on.
    static func stage(
        _ rawPath: String,
        context: ToolContext,
        stores: EngineStores,
        transform: @Sendable (String?) throws(EditRefusal) -> String
    ) async throws -> ToolOutcome {
        guard let workspace = context.workspace else {
            return .failure("This task has no workspace folder, so there is nothing to change.")
        }
        guard let path = normalised(rawPath) else {
            return .failure(
                "\(rawPath) can't be changed: use a relative path inside the workspace (no hidden, build or dependency folders)."
            )
        }
        let taskID = context.task.id
        var copy = try await stores.workspaceCopies.copy(taskID: taskID)
        if copy == nil {
            guard let taken = WorkspaceCopy.capture(taskID: taskID, workspace: workspace) else {
                return .failure("The workspace folder is not there any more.")
            }
            try await stores.workspaceCopies.save(taken)
            copy = taken
        }
        guard var current = copy else { return .failure("The workspace copy could not be read.") }
        let existing = current.files[path]
        if existing == nil, current.baseline[path] == nil,
            FileManager.default.fileExists(atPath: workspace.appendingPathComponent(path).path)
        {
            return .failure(
                "\(path) exists but is not in the reviewable copy (too large, not text, or past the copy's limits), so it can't be changed here."
            )
        }
        let content: String
        do {
            content = try transform(existing)
        } catch {
            return .failure(error.text)
        }
        guard content.utf8.count <= WorkspaceSnapshot.maxFileBytes else {
            return .failure("The proposed \(path) is over \(WorkspaceSnapshot.maxFileBytes / 1024) KiB.")
        }
        current.files[path] = content
        let total = current.files.values.reduce(0) { $0 + $1.utf8.count }
        guard total <= WorkspaceSnapshot.maxTotalBytes * 2 else {
            return .failure("The proposed changes are larger than the copy allows.")
        }
        try await stores.workspaceCopies.update(taskID: taskID) { stored in
            stored.files[path] = content
            stored.applied.remove(path)
            stored.revision = UUID()
        }
        let before = current.baseline[path]
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false).count
        let what = before == nil ? "new file" : before == content ? "unchanged from the folder" : "changed"
        return .result(
            "Proposed \(path) (\(what), \(lines) lines). Not written yet: read_file still shows the folder's original, and the user reviews and approves each proposed file after your turn, so don't say it was applied."
        )
    }
}

/// Why a proposal was refused, in words the model can act on.
struct EditRefusal: Error {
    let text: String
    init(_ text: String) { self.text = text }
}

struct ProposeWriteTool: ToolHandler {
    let stores: EngineStores
    var spec: ToolSpec { EditTools.spec("propose_write") }

    private struct Args: Decodable {
        var path: String
        var content: String
    }

    func call(argumentsJSON: String, context: ToolContext) async throws -> ToolOutcome {
        switch WorkspaceSandbox.decode(
            Args.self,
            from: argumentsJSON,
            allowed: ["path", "content"],
            usage: "Expected {\"path\": string, \"content\": string}."
        ) {
        case .failure(let refusal): return .failure(refusal.text)
        case .success(let args):
            let content = args.content
            return try await EditTools.stage(args.path, context: context, stores: stores) { _ in content }
        }
    }
}

struct ProposeEditTool: ToolHandler {
    let stores: EngineStores
    var spec: ToolSpec { EditTools.spec("propose_edit") }

    private struct Args: Decodable {
        var path: String
        var oldText: String
        var newText: String

        enum CodingKeys: String, CodingKey {
            case path
            case oldText = "old_text"
            case newText = "new_text"
        }
    }

    func call(argumentsJSON: String, context: ToolContext) async throws -> ToolOutcome {
        switch WorkspaceSandbox.decode(
            Args.self,
            from: argumentsJSON,
            allowed: ["path", "old_text", "new_text"],
            usage: "Expected {\"path\": string, \"old_text\": string, \"new_text\": string}."
        ) {
        case .failure(let refusal): return .failure(refusal.text)
        case .success(let args):
            let (old, new, path) = (args.oldText, args.newText, args.path)
            return try await EditTools.stage(path, context: context, stores: stores) {
                current throws(EditRefusal) in
                guard let current else {
                    throw EditRefusal("\(path) doesn't exist; use propose_write to create it.")
                }
                guard !old.isEmpty else { throw EditRefusal("old_text is empty.") }
                let count = current.components(separatedBy: old).count - 1
                guard count == 1 else {
                    throw EditRefusal(
                        count == 0
                            ? "old_text was not found in \(path) (as it stands with your earlier proposals). Read the file and copy the passage exactly."
                            : "old_text appears \(count) times in \(path); include more surrounding lines so it matches once."
                    )
                }
                return current.replacingOccurrences(of: old, with: new)
            }
        }
    }
}
