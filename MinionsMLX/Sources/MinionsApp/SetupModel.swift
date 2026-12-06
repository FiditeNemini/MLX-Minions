import AppKit
import MinionsContainer
import MinionsCore
import MinionsEngine
import MinionsPresentation
import MinionsStore
import Synchronization
import os

/// The first-run checklist's state and actions (p6-firstrun, OP-001). What the checks say is
/// worked out by `SetupChecklist` (MinionsPresentation); this class reads the facts and runs the
/// actions: download the default model through `ModelStore` (resumable, checked file by file,
/// a matching hand-copied folder adopted), and set up Apple Container.
@MainActor @Observable
final class SetupModel {
    static let doneKey = "setup.done"
    static let installerURL = URL(string: "https://github.com/apple/container/releases/latest")!

    let store: ModelStore
    let manifest = DefaultModel.manifest
    /// The model tasks use by default, if one is installed (kept current by `AppModel`).
    var defaultModel: String?
    /// Called when a download finishes, so the app sees the new model at once (no relaunch).
    @ObservationIgnored var onInstalled: (@MainActor () async -> Void)?

    private(set) var modelStatus: ModelStatus?
    private(set) var download: ModelDownload = .idle
    private(set) var container: ContainerSetup?
    private(set) var working: SetupCheck.ID?
    private(set) var problems: [SetupCheck.ID: String] = [:]

    @ObservationIgnored private var downloadTask: Task<Void, Never>?

    // hf-onboarding: the team's recommended models, downloaded from the private repo.
    let recommended = RecommendedModels.all
    /// The store for them: same folder, a fetcher that sends the Hugging Face token to the Hub.
    let teamStore: ModelStore
    var teamStatus: [String: ModelStatus] = [:]
    var teamDownloads: [String: ModelDownload] = [:]
    var hasToken = false
    var tokenProblem: String?
    @ObservationIgnored var teamTasks: [String: Task<Void, Never>] = [:]
    static let log = Logger(subsystem: "com.willdee.minions", category: "setup")

    init(modelsRoot: URL) {
        store = ModelStore(root: modelsRoot)
        teamStore = ModelStore(
            root: modelsRoot,
            fetcher: URLSessionRangeFetcher(token: { await SetupModel.readToken() })
        )
    }

    var checklist: SetupChecklist {
        SetupChecklist(
            SetupFacts(
                model: .init(id: manifest.id, revision: manifest.revision, totalBytes: manifest.totalSize),
                modelStatus: modelStatus,
                defaultModel: defaultModel,
                download: download,
                container: container,
                working: working,
                problems: problems
            )
        )
    }

    var isDone: Bool {
        get { UserDefaults.standard.bool(forKey: Self.doneKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.doneKey) }
    }

    /// Reads every fact again. The container probe runs CLI calls, so it shows "Checking…" first.
    func refresh() async {
        await onInstalled?()
        modelStatus = try? store.status(manifest)
        refreshTeam()
        hasToken = await Self.readToken() != nil
        container = nil
        let step = await AppleContainerSandbox().setupStep()
        container =
            switch step {
            case .notInstalled: .notInstalled
            case .serviceStopped(let v): .serviceStopped(version: v)
            case .imageMissing(let v): .imageMissing(version: v)
            case .ready(let v): .ready(version: v)
            }
    }

    func perform(_ action: SetupAction) {
        switch action {
        case .downloadModel: startDownload()
        case .pauseDownload: downloadTask?.cancel()
        case .openInstaller: NSWorkspace.shared.open(Self.installerURL)
        case .startService:
            containerStep(.containerService) { try await AppleContainerSandbox.startService() }
        case .downloadImage:
            // The sandbox's own readiness check pulls the pinned image by digest (D-028).
            containerStep(.sandboxImage) {
                if case .unavailable(let why) = await AppleContainerSandbox().availability() {
                    throw SetupProblem(why.prefix(1).uppercased() + why.dropFirst())
                }
            }
        }
    }

    // MARK: Model download

    private func startDownload() {
        guard downloadTask == nil else { return }
        download = .running(nil, rate: nil)
        let store = store
        let manifest = manifest
        let meter = Mutex(DownloadMeter())
        Self.log.info("model download started: \(manifest.id, privacy: .public)")
        downloadTask = Task {
            let outcome: ModelDownload
            do {
                try await store.install(manifest) { [weak self] progress in
                    let now = Date()
                    let report: (DownloadProgress, Double?)? = meter.withLock { meter in
                        meter.record(bytes: progress.doneBytes, at: now)
                        guard
                            meter.shouldReport(done: progress.doneBytes, total: progress.totalBytes, at: now)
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
                        guard let self, self.download.isRunning else { return }
                        self.download = .running(report.0, rate: report.1)
                    }
                }
                outcome = .idle
                Self.log.info("model installed: \(manifest.id, privacy: .public)")
            } catch is CancellationError {
                outcome = .idle
                Self.log.info("model download paused")
            } catch {
                outcome = .failed(error.localizedDescription)
                Self.log.error("model download failed: \(error.localizedDescription, privacy: .public)")
            }
            self.download = outcome
            self.downloadTask = nil
            self.modelStatus = try? store.status(manifest)
            await self.onInstalled?()
        }
    }

    // MARK: Container steps

    private func containerStep(_ id: SetupCheck.ID, _ work: @escaping @Sendable () async throws -> Void) {
        guard working == nil else { return }
        working = id
        problems[id] = nil
        Task {
            do {
                try await work()
            } catch {
                let text = (error as? LocalizedError)?.errorDescription ?? "\(error)"
                problems[id] = text.hasSuffix(".") ? text : text + "."
                Self.log.error(
                    "setup step \(id.rawValue, privacy: .public) failed: \(text, privacy: .public)"
                )
            }
            working = nil
            await refresh()
        }
    }
}

private struct SetupProblem: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}
