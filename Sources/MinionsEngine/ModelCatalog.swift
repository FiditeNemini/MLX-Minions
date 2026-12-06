import Foundation
import MinionsCore

// RT-007 (D-036): the models a backend can run, and which one is the default. The backend's
// `model` routes each generation by `GenerationRequest.modelID` (nil: the default).

/// One installed model.
public struct ModelEntry: Sendable, Hashable, Identifiable, Codable {
    /// Its folder name in the models folder; what agents and tasks name.
    public var id: String
    /// Bytes of its weight files: about what it takes in memory once loaded.
    public var sizeBytes: Int64
    /// Loaded in memory now.
    public var isLoaded: Bool
    /// D-081: the model's own context window in tokens (config.json; a GGUF model's server slot),
    /// nil when unknown. The user's per-model limit can only lower it.
    public var contextWindow: Int?
    /// D-101: for an external engine, where it runs ("Claude style at 192.168.1.20:8000").
    public var external: String?

    public init(
        id: String,
        sizeBytes: Int64,
        isLoaded: Bool = false,
        contextWindow: Int? = nil,
        external: String? = nil
    ) {
        self.external = external
        self.contextWindow = contextWindow
        self.id = id
        self.sizeBytes = sizeBytes
        self.isLoaded = isLoaded
    }
}

public protocol ModelCatalog: Sendable {
    /// Every model that can run now, by id. Reads the models folder again each time.
    func installed() async -> [ModelEntry]
    /// The default model's id, or nil when none is installed.
    func defaultModelID() async -> String?
}

/// A catalog of one fixed model: the stub, tests, and backends built around one model.
public struct FixedModelCatalog: ModelCatalog {
    public let id: String
    public init(id: String) { self.id = id }
    public func installed() async -> [ModelEntry] { [ModelEntry(id: id, sizeBytes: 0, isLoaded: true)] }
    public func defaultModelID() async -> String? { id }
}

extension EngineBackend {
    /// Backends that run one model offer just that one.
    public var models: any ModelCatalog { FixedModelCatalog(id: model.modelName) }
}

/// Versions of how each model is driven per task type. Append-only: a save is a new version.
public protocol ModelProfileStore: Sendable {
    /// Every version of every profile, oldest first.
    func profiles() async throws -> [ModelProfile]
    /// Validates and stores `profile` as the next version for its model and type; returns it as
    /// stored (version and time set by the store).
    func save(_ profile: ModelProfile) async throws -> ModelProfile
}

extension ModelProfileStore {
    public func current(for model: String, type: TaskType) async throws -> ModelProfile? {
        ModelProfile.current(for: model, type: type, in: try await profiles())
    }
}

/// What a task runs on: chosen once, at its first run, and recorded on the task.
public struct ModelChoice: Sendable, Equatable {
    public var modelID: String
    public var profile: ModelProfile?

    public init(modelID: String, profile: ModelProfile?) {
        self.modelID = modelID
        self.profile = profile
    }

    /// The model for `task`: what it recorded, else its agent's model, else the default. Throws
    /// a message for the user when there is none or it isn't installed: never another model.
    /// The failure text when no model is installed (`FailureCode.modelUnavailable`).
    public static let noModelReason = "No model is installed. Download one in Setup."

    public static func resolve(
        task: TaskRecord,
        agent: AgentProfile,
        catalog: any ModelCatalog,
        profiles: any ModelProfileStore
    ) async throws -> ModelChoice {
        if let recorded = task.modelID { return ModelChoice(modelID: recorded, profile: task.modelProfile) }
        let installed = await catalog.installed().map(\.id)
        let wanted: String
        if let named = agent.model {
            guard installed.contains(named) else {
                throw MinionsError.modelUnavailable(
                    "\(agent.name)'s model \(named) isn't installed. Choose another for \(agent.name) on the Agents page, or install it."
                )
            }
            wanted = named
        } else {
            guard let fallback = await catalog.defaultModelID(), installed.contains(fallback) else {
                throw MinionsError.modelUnavailable(noModelReason)
            }
            wanted = fallback
        }
        return ModelChoice(
            modelID: wanted,
            profile: try await profiles.current(for: wanted, type: task.taskType)
        )
    }
}
