import Foundation
import MinionsCore
import MinionsEngine
import MinionsPresentation
import MinionsStore
import Synchronization

/// hf-onboarding: pick and download the team's recommended models (`RecommendedModels`) from the
/// private Hugging Face repo. The read token lives in the Keychain and goes to huggingface.co
/// only (`HubAuthorization`). Downloads are resumable and checked file by file, as the default.
extension SetupModel {
    /// This Mac's unified memory in GB.
    var memoryGB: Int { Int(ProcessInfo.processInfo.physicalMemory >> 30) }

    static func readToken() async -> String? {
        guard let key = try? CredentialKey(RecommendedModels.tokenKey),
            let secret = try? await KeychainCredentialStore().secret(for: key)
        else { return nil }
        let token = String(decoding: secret.bytes, as: UTF8.self)
        return token.isEmpty ? nil : token
    }

    func saveToken(_ token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task {
            do {
                try await KeychainCredentialStore().set(
                    Secret(trimmed),
                    for: CredentialKey(RecommendedModels.tokenKey)
                )
                hasToken = true
                tokenProblem = nil
                Self.log.info("Hugging Face token saved to the Keychain")
            } catch {
                tokenProblem = "Couldn't save the token: \(error.localizedDescription)"
            }
        }
    }

    func removeToken() {
        Task {
            try? await KeychainCredentialStore().remove(CredentialKey(RecommendedModels.tokenKey))
            hasToken = false
        }
    }

    func refreshTeam() {
        for entry in recommended {
            teamStatus[entry.id] = try? teamStore.status(entry.manifest)
        }
    }

    func pauseTeam(_ id: String) {
        teamTasks[id]?.cancel()
    }

    func downloadTeam(_ entry: RecommendedModels.Entry) {
        guard teamTasks[entry.id] == nil else { return }
        teamDownloads[entry.id] = .running(nil, rate: nil)
        let store = teamStore
        let manifest = entry.manifest
        let meter = Mutex(DownloadMeter())
        Self.log.info("team model download started: \(manifest.id, privacy: .public)")
        teamTasks[entry.id] = Task {
            let outcome: ModelDownload
            do {
                try await store.install(manifest) { [weak self] progress in
                    let now = Date()
                    let report: (DownloadProgress, Double?)? = meter.withLock { meter in
                        meter.record(bytes: progress.doneBytes, at: now)
                        guard
                            meter.shouldReport(
                                done: progress.doneBytes,
                                total: progress.totalBytes,
                                at: now
                            )
                        else { return nil }
                        return (
                            DownloadProgress(
                                path: progress.path,
                                doneBytes: progress.doneBytes,
                                totalBytes: progress.totalBytes
                            ),
                            meter.rate
                        )
                    }
                    guard let report else { return }
                    Task { @MainActor in
                        guard let self, self.teamDownloads[manifest.id]?.isRunning == true else {
                            return
                        }
                        self.teamDownloads[manifest.id] = .running(report.0, rate: report.1)
                    }
                }
                outcome = .idle
                Self.log.info("team model installed: \(manifest.id, privacy: .public)")
            } catch is CancellationError {
                outcome = .idle
            } catch {
                let text = error.localizedDescription
                // The Hub answers 401 without a token and 403/404 without access to the repo.
                outcome = .failed(
                    text.contains("HTTP 401") || text.contains("HTTP 403") || text.contains("HTTP 404")
                        ? "Hugging Face refused the download (\(text)). Check that your token is saved and that your account has access to \(RecommendedModels.repo)."
                        : text
                )
                Self.log.error(
                    "team model download failed: \(manifest.id, privacy: .public): \(text, privacy: .public)"
                )
            }
            self.teamDownloads[manifest.id] = outcome
            self.teamTasks[manifest.id] = nil
            self.teamStatus[manifest.id] = try? store.status(manifest)
            await self.onInstalled?()
        }
    }
}
