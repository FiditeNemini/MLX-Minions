import Foundation
import MinionsCore
import MinionsEngine
import MinionsTelemetry

/// Builds the `EngineStores` set. The composition roots (app, CLIs) call this; everything else
/// sees only the engine's protocols.
public enum MinionsStores {
    /// Folder name under Application Support. Matches the app's display name, so it never
    /// collides with the Tauri Minions app's data (NOTES D-015).
    public static let folderName = "MLX-Minions"
    /// D-119: a telemetry build's data sits beside the normal app's, never in it (models are
    /// shared: they live under `folderName`).
    #if MINIONS_DEBUG_TELEMETRY
        public static let dataFolderName = "MLX-Minions Telemetry"
    #else
        public static let dataFolderName = folderName
    #endif
    public static let databaseName = "minions.sqlite"
    public static let artifactsFolderName = "artifacts"
    /// Dev knob: a different data folder, e.g. for a scratch run.
    public static let directoryEnvironmentKey = "MINIONS_DATA"

    /// `$MINIONS_DATA` when set, else `~/Library/Application Support/MLX-Minions` (`MLX-Minions
    /// Telemetry` in a telemetry build).
    public static func defaultDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment[directoryEnvironmentKey], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return URL.applicationSupportDirectory.appendingPathComponent(dataFolderName, isDirectory: true)
    }

    /// Opens (creating if needed) the database and artifact folder in `directory`, with
    /// credentials in the Keychain. The folder is private to the user (0700).
    public static func open(
        directory: URL = defaultDirectory(),
        keychainService: String = KeychainCredentialStore.defaultService
    ) throws -> EngineStores {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let database = try MinionsDatabase(url: directory.appendingPathComponent(databaseName))
        return try assemble(
            database: database,
            artifactRoot: directory.appendingPathComponent(artifactsFolderName, isDirectory: true),
            credentials: KeychainCredentialStore(service: keychainService)
        )
    }

    /// A private in-memory database, artifacts in a fresh temporary folder and credentials in
    /// memory. For the stub backend and tests: nothing outlives the process.
    public static func inMemory() throws -> EngineStores {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-minions-\(UUID().uuidString)", isDirectory: true)
        return try assemble(
            database: MinionsDatabase.inMemory(),
            artifactRoot: root,
            credentials: InMemoryCredentialStore()
        )
    }

    private static func assemble(
        database: MinionsDatabase,
        artifactRoot: URL,
        credentials: any CredentialStore
    ) throws -> EngineStores {
        let taskStore = GRDBTaskStore(database: database)
        // One outbox per database: the ledger wakes this instance's subscribers.
        let outbox = GRDBStatusOutbox(database: database)
        let messages = GRDBMessageStore(database: database)
        return EngineStores(
            agents: taskStore,
            tasks: taskStore,
            lifecycle: TaskLedger(database: database, outbox: outbox),
            audit: GRDBAuditLog(database: database),
            status: outbox,
            // RT-015: a delivered message lets its recipient's tasks read the attached artifacts.
            artifacts: try FileArtifactStore(
                database: database,
                root: artifactRoot,
                extraAccess: { record, reader in
                    try await messages.isShared(artifactID: record.id, withAgent: reader.agentID)
                }
            ),
            messages: messages,
            credentials: credentials,
            workspaceCopies: GRDBWorkspaceCopyStore(database: database),
            modelProfiles: GRDBModelProfileStore(database: database),
            improvement: GRDBImprovementStore(database: database),
            toolsets: GRDBToolsetStore(database: database),
            templates: GRDBTemplateStore(database: database),
            schedules: GRDBScheduleStore(database: database),
            skills: GRDBSkillStore(database: database),
            tuning: GRDBTuningStore(database: database),
            history: GRDBImportedHistoryStore(database: database),
            recordings: GRDBObserverRecordingStore(database: database),
            memory: GRDBImprovementMemoryStore(database: database)
        )
    }
}
