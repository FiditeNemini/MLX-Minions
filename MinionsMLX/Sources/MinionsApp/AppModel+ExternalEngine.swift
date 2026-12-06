import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore

/// external-engine (D-101): Settings ▸ Models ▸ Add External Engine…: a folder in the models
/// folder with `engine.json`, its key (if any) in the Keychain.
extension AppModel {
    /// The models the server says it serves (a few seconds at most), or why not.
    func engineModels(_ spec: ExternalEngineSpec, key: String) async -> (ids: [String], problem: String?) {
        do {
            let ids = try await EndpointModelList.fetch(
                spec.endpoint,
                flavour: spec.flavour,
                apiKey: key.isEmpty ? nil : key
            )
            return ids.isEmpty ? ([], "The server listed no models; type the model's id.") : (ids, nil)
        } catch {
            return ([], AppModel.message(error))
        }
    }

    /// One short reply through the engine, to show it works before saving.
    func testEngine(_ spec: ExternalEngineSpec, key: String) async -> String {
        do {
            let client = try spec.client(apiKey: key.isEmpty ? nil : key)
            var text = ""
            let started = Date()
            for try await event in client.generate(
                GenerationRequest(
                    messages: [ChatMessage(role: .user, content: "Reply with the word OK.")],
                    maxTokens: 256,
                    temperature: 0,
                    enableThinking: false
                )
            ) {
                if case .text(let piece) = event { text += piece }
            }
            let reply = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return reply.isEmpty
                ? "It answered, but with no text."
                : "It answered \"\(reply.prefix(40))\" in \(String(format: "%.1f", Date().timeIntervalSince(started))) s."
        } catch {
            return
                "Couldn't reach it: \(AppModel.message(EndpointAddress.explain(error, endpoint: spec.endpoint)))"
        }
    }

    /// Writes the engine's folder and key; nil when saved, else why not.
    func addExternalEngine(name: String, spec: ExternalEngineSpec, key: String) async -> String? {
        let folderName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try ModelID.validate(folderName)
            try spec.validate()
        } catch {
            return "\(error)"
        }
        let folder = setup.store.root.appendingPathComponent(folderName, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: folder.path) else {
            return "A model called \(folderName) already exists."
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try spec.encoded().write(to: folder.appendingPathComponent(ExternalEngineSpec.fileName))
            let credential = try ExternalEngineSpec.credentialKey(folder: folderName)
            if !key.isEmpty {
                try await KeychainCredentialStore().set(Secret(key), for: credential)
            }
        } catch {
            return AppModel.message(error)
        }
        await refreshModels()
        return nil
    }
}
