import Foundation
import MinionsPresentation
import os

/// Settings ▸ Models ▸ Add Model… (UAT 23 Nov): copies a checked MLX model folder into the models
/// folder. The copy goes to a hidden folder first and is renamed when complete, so a half-copied
/// model is never listed; the original is left where it was.
extension AppModel {
    /// Nil when the model was added, else why not.
    func addModel(from source: URL) async -> String? {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let root = setup.store.root
        let name = source.lastPathComponent
        let files = (try? fm.contentsOfDirectory(atPath: source.path)) ?? []
        if let problem = ModelFolderCheck.problem(
            files: files,
            name: name,
            existing: installedModels.map(\.id) + ((try? fm.contentsOfDirectory(atPath: root.path)) ?? [])
        ) {
            return problem
        }
        addingModel = name
        defer { addingModel = nil }
        let staging = root.appendingPathComponent(".adding-\(UUID().uuidString)", isDirectory: true)
        let target = root.appendingPathComponent(name, isDirectory: true)
        Self.modelsLog.info("copying model \(name, privacy: .public) into the models folder")
        let result: String? = await Task.detached {
            do {
                try fm.createDirectory(at: root, withIntermediateDirectories: true)
                try fm.copyItem(at: source, to: staging)
                try fm.moveItem(at: staging, to: target)
                return nil
            } catch {
                try? fm.removeItem(at: staging)
                return "Couldn't copy it: \(error.localizedDescription)"
            }
        }.value
        await refreshModels()
        return result
    }
}
