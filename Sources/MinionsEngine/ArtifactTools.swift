import Foundation
import MinionsCore

// RT-016: the model-facing artifact tools. An artifact belongs to the task that saved it; another
// task reads it only through a delegation grant or a delivered message. Names are validated by the
// store and never reach a path. Content read back is untrusted data.

public enum ArtifactTools {
    /// Artifacts one task may save.
    public static let maxPerTask = 64

    public static func all(stores: EngineStores) -> [any ToolHandler] {
        [
            SaveArtifactTool(artifacts: stores.artifacts), ListArtifactsTool(stores: stores),
            ReadArtifactTool(artifacts: stores.artifacts),
        ]
    }

    static func line(_ record: ArtifactRecord, note: String) -> String {
        "\(record.id.uuidString.lowercased())  \(record.name)  \(record.byteSize) bytes  (\(note))"
    }

    static func message(for error: ArtifactError) -> String {
        switch error {
        case .invalid(.emptyName), .invalid(.nameHasDisallowedCharacter), .invalid(.nameStartsWithDot):
            "Use a plain file name: letters, digits, . _ - only, not starting with a dot."
        case .invalid(.nameTooLong(let limit)): "The name is longer than \(limit) bytes."
        case .invalid: "That artifact is not valid."
        case .tooLarge(let limit): "The artifact would be larger than \(limit) bytes."
        case .notFound: "There is no artifact with that id that you can read."
        case .corrupted, .blobMissing: "That artifact's content is damaged and cannot be read."
        case .unsafePath, .invalidRecord, .io: "Artifact storage failed."
        }
    }
}

/// Decodes a tool's arguments, refusing unknown keys (the schema says `additionalProperties: false`).
func decodeToolArguments<T: Decodable>(_ type: T.Type, from json: String, allowed: Set<String>) -> T? {
    let data = Data(json.utf8)
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        Set(object.keys).isSubset(of: allowed)
    else { return nil }
    return try? JSONDecoder().decode(T.self, from: data)
}

extension ToolContext {
    var reader: ArtifactReader { ArtifactReader(taskID: task.id, agentID: agent.id) }
}

struct SaveArtifactTool: ToolHandler {
    let artifacts: any ArtifactStore
    var spec: ToolSpec { BuiltinTools.spec("save_artifact") }

    private struct Args: Decodable {
        var name: String
        var content: String
        var appendTo: String?

        private enum CodingKeys: String, CodingKey {
            case name, content
            case appendTo = "append_to"
        }
    }

    func call(argumentsJSON: String, context: ToolContext) async throws -> ToolOutcome {
        guard
            let args = decodeToolArguments(
                Args.self,
                from: argumentsJSON,
                allowed: ["name", "content", "append_to"]
            )
        else { return .failure("Expected {\"name\": string, \"content\": string, \"append_to\": string?}.") }
        do {
            var data = Data()
            if let previous = args.appendTo {
                // Only this task's own artifact can be extended: appending is not a way to copy
                // someone else's file under a new owner.
                guard let id = UUID(uuidString: previous),
                    let record = try await artifacts.record(id: id), record.taskID == context.task.id
                else { return .failure("append_to must be the id of an artifact this task saved.") }
                data = try await artifacts.read(id: id, as: context.reader)
            }
            data.append(Data(args.content.utf8))
            guard try await artifacts.list(taskID: context.task.id).count < ArtifactTools.maxPerTask else {
                return .failure("This task has already saved \(ArtifactTools.maxPerTask) artifacts.")
            }
            let saved = try await artifacts.put(
                data,
                draft: ArtifactDraft(
                    name: args.name,
                    mediaType: "text/plain",
                    taskID: context.task.id,
                    agentID: context.agent.id
                )
            )
            return .result(
                "Saved \(saved.name) as artifact \(saved.id.uuidString.lowercased()) (\(saved.byteSize) bytes)."
            )
        } catch let error as ArtifactError {
            return .failure(ArtifactTools.message(for: error))
        }
    }
}

struct ListArtifactsTool: ToolHandler {
    let stores: EngineStores
    var spec: ToolSpec { BuiltinTools.spec("list_artifacts") }

    func call(argumentsJSON: String, context: ToolContext) async throws -> ToolOutcome {
        do {
            var seen = Set<UUID>()
            var lines: [String] = []
            for record in try await stores.artifacts.list(taskID: context.task.id)
            where seen.insert(record.id).inserted {
                lines.append(ArtifactTools.line(record, note: "saved by this task"))
            }
            for record in try await stores.artifacts.granted(toTask: context.task.id)
            where seen.insert(record.id).inserted {
                lines.append(ArtifactTools.line(record, note: "shared by a delegation"))
            }
            // Attachments of the messages `read_messages` shows, still checked one by one.
            let inbox = try await stores.messages.inbox(
                agentID: context.agent.id,
                limit: MessageRules.inboxPage
            )
            for id in inbox.flatMap(\.artifactIDs) where !seen.contains(id) {
                guard try await stores.artifacts.canRead(id: id, by: context.reader),
                    let record = try await stores.artifacts.record(id: id)
                else { continue }
                seen.insert(id)
                lines.append(ArtifactTools.line(record, note: "shared in a message"))
            }
            return .result(lines.isEmpty ? "No artifacts yet." : lines.joined(separator: "\n"))
        } catch let error as ArtifactError {
            return .failure(ArtifactTools.message(for: error))
        }
    }
}

struct ReadArtifactTool: ToolHandler {
    let artifacts: any ArtifactStore
    var spec: ToolSpec { BuiltinTools.spec("read_artifact") }

    private struct Args: Decodable { var id: String }

    func call(argumentsJSON: String, context: ToolContext) async throws -> ToolOutcome {
        guard let args = decodeToolArguments(Args.self, from: argumentsJSON, allowed: ["id"]) else {
            return .failure("Expected {\"id\": an artifact id}.")
        }
        // UAT 30 Nov: a guessed name read like a format error, so the Improver kept guessing.
        guard let id = UUID(uuidString: args.id.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return .failure(
                "There is no artifact with the id \"\(args.id.prefix(80))\". Artifact ids look like f706662d-6f6c-49e2-b581-65d161cfc7a8 and come from list_artifacts or save_artifact; don't guess them. Task history isn't stored as artifacts."
            )
        }
        do {
            let data = try await artifacts.read(id: id, as: context.reader)
            guard let text = String(data: data, encoding: .utf8) else {
                return .failure("That artifact is not text (\(data.count) bytes).")
            }
            return .result(text.isEmpty ? "(empty artifact)" : text)
        } catch let error as ArtifactError {
            return .failure(ArtifactTools.message(for: error))
        }
    }
}
