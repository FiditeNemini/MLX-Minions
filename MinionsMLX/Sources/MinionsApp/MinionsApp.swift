import MinionsCore
import MinionsEngine
import MinionsMLX
import MinionsPresentation
import MinionsStore
import MinionsTelemetry
import MinionsWeb
import SwiftUI
import Tweakbench
import UserNotifications
import os

@main
struct MinionsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup("MLX-Minions", id: AppModel.mainWindowID) {
            RootView()
                .environment(model)
                .frame(minWidth: 960, minHeight: 620)
                .task {
                    delegate.queue = model.queue
                    let fetcher = model.mlx.webFetcher
                    let exit = model.mlx.exit
                    let library = model.mlx.library
                    delegate.stopWeb = {
                        await fetcher.stopAll()
                        await exit.stop()
                        // D-039: GGUF models' llama-servers.
                        await library.stopServers()
                    }
                    await model.startUp()
                }
                .task { await model.watchStatus() }
                .task { await model.unloadIdleModels() }
                .task { await model.watchExit() }
                .task { await model.runSchedules() }
                .task { await model.watchImageHealth() }
                .task { await model.startObserverIfOn() }
                .task { await model.startEditorsIfOn() }
                .task { await model.flushTelemetry() }
                .tweakbench()  // debug-only live layout tweaks (⌥⌘T); inert in shipping builds
        }
        Settings {
            SettingsView()
                .environment(model)
        }
        // UAT 23 Nov: the Settings window resizes (down to its minimum).
        .windowResizability(.contentMinSize)
        .commands { AgentsCommands(model: model) }
        // Safety monitor (D-065): its own window, e.g. for a second screen.
        Window("Safety Monitor", id: "safety-monitor") {
            SafetyMonitorWindow()
                .environment(model)
                .frame(minWidth: 760, minHeight: 480)
                .tweakTag("monitor.page")
        }
        .defaultSize(width: 1100, height: 760)
        // theme-editor: edit a theme's values on a mock of the app.
        Window("Theme Editor", id: "theme-editor") {
            ThemeEditorWindow()
                .environment(model)
                .appTheme(model.theme)
                .tweakTag("themeEditor.page")
        }
    }
}

/// The Agents menu (D-065): open the Safety Monitor; pause or resume every agent.
struct AgentsCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandMenu("Agents") {
            Button("Safety Monitor") { openWindow(id: "safety-monitor") }
                .keyboardShortcut("m", modifiers: [.command, .option])
            Divider()
            Button(model.agentsPaused ? "Resume Agents" : "Pause All Agents") {
                model.setAgentsPaused(!model.agentsPaused)
            }
            .keyboardShortcut("p", modifiers: [.command, .option])
        }
        // UAT 26 Nov: Help ▸ MLX-Minions Help said "Help isn't available"; it opens the
        // Help & Feedback page instead (the main window is brought forward, or reopened).
        CommandGroup(replacing: .help) {
            Button("MLX-Minions Help") { showMain(.help) }
                .keyboardShortcut("?", modifiers: .command)
            // tel-bundle (D-120): a telemetry build only.
            if model.canExportDebugBundle {
                Button("Export Debug Bundle") {
                    Task { _ = await model.exportDebugBundle() }
                }
                .keyboardShortcut("d", modifiers: [.command, .option])
            }
        }
    }

    @MainActor private func showMain(_ screen: Screen) {
        model.screen = screen
        NSApp.activate()
        if let window = NSApp.windows.first(where: {
            $0.identifier?.rawValue.hasPrefix(AppModel.mainWindowID) == true
        }) {
            window.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: AppModel.mainWindowID)
        }
    }
}

/// Quit (D-017): running tasks are marked interrupted before the process ends, so they never
/// look cancelled by the user and never look as if they were still running.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var queue: TaskQueue?
    /// Stops the proxy, a managed SearXNG (D-033) and the managed exit (D-054) at quit.
    var stopWeb: (@Sendable () async -> Void)?
    private var stopping = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let queue else { return .terminateNow }
        if !stopping {
            stopping = true
            let stopWeb = self.stopWeb
            Task {
                await queue.stop()
                await stopWeb?()
                // tel-build: the last records (the interrupted runs) reach the files.
                DebugTelemetry.record(TelemetryEvent("ui", "quit"))
                DebugTelemetry.flush()
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }
}

/// App-wide state. The one line that picks the backend lives here.
@MainActor @Observable
final class AppModel {
    /// The main window's scene id (Help ▸ MLX-Minions Help brings it forward).
    static let mainWindowID = "main"
    let engine: MinionsEngine
    /// The one task queue of this process: the screens submit, answer and cancel through it.
    let queue: TaskQueue
    /// UAT 30 Nov: running turns' reasoning and text as they stream, for an open thread.
    let live = LiveTurns()
    /// The first launch opens on the first-run checklist (OP-001) until it is finished or skipped.
    var screen: Screen = UserDefaults.standard.bool(forKey: SetupModel.doneKey) ? .dashboard : .setup
    /// The first-run checklist: model download and Apple Container (p6-firstrun).
    let setup: SetupModel
    /// Every task this app knows about, kept current by the status outbox (`watchStatus`).
    var tasks = TaskList()
    /// The toolbar's New task asks the Tasks page to open its composer (p6-tasks).
    var composing = false
    /// The task shown in the Tasks page's thread.
    var selectedTaskID: UUID?
    /// The artifact shown on the Artifacts page (p6-pages); set by a message's attachment.
    var selectedArtifactID: UUID?
    /// A task the Audit page opens filtered to (from a task's thread).
    var auditTaskFilter: UUID?
    /// Bumped for a task each time its status event arrives, so an open thread re-reads it.
    var revisions: [UUID: Int] = [:]
    var agents: [AgentProfile] = []
    /// D-110: the editor (ACP) socket while Settings ▸ Editors is on, and why it couldn't start.
    var editorsServer: ACPSocketServer?
    var editorsProblem: String?
    nonisolated static let editorsLog = Logger(subsystem: "com.willdee.minions", category: "editors")
    /// D-080: team colours and list order.
    var teamStyles: [TeamStyle] = []
    /// The web switch and search choice (ST-004, D-031, D-033), persisted; applied to the queue
    /// and the backend at launch and whenever Settings changes them (`applyWebSettings`).
    var web = WebSettings(stored: UserDefaults.standard.data(forKey: AppModel.webKey)) {
        didSet { UserDefaults.standard.set(web.stored, forKey: Self.webKey) }
    }
    static let webKey = "settings.web"
    var webEnabled: Bool { web.enabled }
    /// The search choice the backend is using now, or why the chosen one was refused.
    var searchProblem: String?
    /// The managed exit (D-054): off, starting, carrying traffic, or why not. While it isn't
    /// ready the proxy refuses every request.
    var exitState: ExitState = .off
    /// Reconciliations of the managed exit run one after another, never overlapping.
    @ObservationIgnored var exitWorkTask: Task<Void, Never>?
    /// The settings the running managed exit was started with (`ManagedExitModel.exitKey`).
    @ObservationIgnored var exitStartedWith: String?
    /// The MLX backend: every model in the models folder, loaded on demand (RT-007, D-036).
    let mlx: MLXBackend
    /// Installed models, the default, and the model profiles, refreshed by `refreshModels`.
    var installedModels: [ModelEntry] = []
    /// The model folder being copied in by Add Model…, if any.
    var addingModel: String?
    var defaultModelID: String?
    var profiles: [ModelProfile] = []
    var idleUnload =
        IdleUnload(rawValue: UserDefaults.standard.string(forKey: AppModel.idleKey) ?? "") ?? .oneHour
    {
        didSet {
            UserDefaults.standard.set(idleUnload.rawValue, forKey: Self.idleKey)
            mlx.library.setIdleUnload(idleUnload.duration)
        }
    }
    /// D-037: how many tasks run at once, and generations at once on one model.
    var tasksAtOnce = AppModel.stored(AppModel.tasksKey, default: 4) {
        didSet {
            UserDefaults.standard.set(tasksAtOnce, forKey: Self.tasksKey)
            Task { await queue.setMaxConcurrent(tasksAtOnce) }
        }
    }
    var generationsPerModel = AppModel.stored(AppModel.parallelKey, default: 4) {
        didSet {
            UserDefaults.standard.set(generationsPerModel, forKey: Self.parallelKey)
            mlx.library.setParallel(generationsPerModel)
        }
    }
    static let tasksKey = "models.tasksAtOnce"
    static let parallelKey = "models.generationsPerModel"
    /// D-068: GB of prompt caches kept per loaded model (0: off).
    var promptCacheGB = AppModel.stored(AppModel.promptCacheKey, default: 2) {
        didSet {
            UserDefaults.standard.set(promptCacheGB, forKey: Self.promptCacheKey)
            mlx.library.setPromptCacheBytes(promptCacheGB << 30)
        }
    }
    static let promptCacheKey = "models.promptCacheGB"
    /// D-081: the most context each model's tasks may use (tokens, by model id); a model not
    /// listed uses its own window.
    var contextLimits: [String: Int] =
        (UserDefaults.standard.dictionary(forKey: AppModel.contextLimitsKey) as? [String: Int]) ?? [:]
    {
        didSet {
            UserDefaults.standard.set(contextLimits, forKey: Self.contextLimitsKey)
            mlx.library.setContextLimits(contextLimits)
        }
    }
    static let contextLimitsKey = "models.contextLimits"
    /// D-141 (experimental): depth loop per model id, 2 or 3 passes; absent is off (the default).
    var depthLoops: [String: Int] = DepthLoop.sanitized(
        (UserDefaults.standard.dictionary(forKey: AppModel.depthLoopsKey) as? [String: Int]) ?? [:]
    )
    {
        didSet {
            UserDefaults.standard.set(depthLoops, forKey: Self.depthLoopsKey)
            mlx.library.setDepthLoops(depthLoops)
        }
    }
    static let depthLoopsKey = "models.depthLoops"

    /// D-081, D-083: what a model's tasks may use: the user's limit up to the model's window, else
    /// 32K. nil (the default model) resolves to the default; nil when no such model is installed.
    func modelContextLimit(_ id: String?) -> Int? {
        guard let id = id ?? defaultModelID,
            let entry = installedModels.first(where: { $0.id == id })
        else { return nil }
        return ContextBudget.modelLimit(native: entry.contextWindow, chosen: contextLimits[id])
    }
    static func stored(_ key: String, default value: Int) -> Int {
        let n = UserDefaults.standard.integer(forKey: key)
        return n > 0 ? min(n, 16) : value
    }
    static let defaultModelKey = "models.default"
    static let idleKey = "models.idleUnload"
    /// The last action the queue refused, shown until dismissed.
    var actionProblem: String?
    /// Appearance (theme template v1.1.0), persisted by raw value.
    var themeID: ThemeID = ThemeID(storedValue: UserDefaults.standard.string(forKey: AppModel.themeKey)) {
        didSet {
            UserDefaults.standard.set(themeID.rawValue, forKey: Self.themeKey)
            syncObserverThemes()
        }
    }
    static let themeKey = "appearance.theme"
    /// Every theme: Native, the built-ins and the user's Themes folder (`reloadThemes`).
    var themes = ThemeCatalog.load(userFolder: AppModel.themesFolder)
    /// The theme open in the Theme Editor window (always one of the user's own files).
    var editingTheme: ThemeID?
    /// p8-templates: the template the composer fills itself from when it opens.
    var templateToStart: TaskTemplate?
    /// The agent the composer opens with (Agents ▸ New Task for agent), then cleared.
    var agentToStart: UUID?
    /// Bumped when the notifications switch changes (it lives in UserDefaults).
    var notificationsRevision = 0
    /// Bumped as schedules run or change, so the Schedules page reloads.
    var schedulesRevision = 0
    /// p8-image-health (OP-002): the latest sandbox image check.
    var sandboxHealth: SandboxHealthReport?
    @ObservationIgnored let imageHealth: ImageHealthMonitor
    /// p7-observer (D-052): the loopback viewer page; off until switched on.
    @ObservationIgnored let observer: ObserverServer
    /// UAT 24 Nov: benchmark and tuning runs outlive their pages.
    let bench = BenchSession()
    let tuning = TuningSession()
    /// Toolsets ▸ Sandbox: what the image holds, read on request.
    let inventory = InventorySession()
    var observerURL: URL?
    /// D-057: the board's addresses on the local network (LAN access on).
    var observerLANURLs: [URL] = []
    let notificationRouter = NotificationRouter()
    /// Set when the data folder could not be opened or recovered; shown until the app is fixed
    /// and relaunched. The app then runs on in-memory stores and nothing is saved.
    var storeProblem: String?
    /// p8-backup: what launch did with a staged restore (shown until dismissed).
    var restoreNotice: String?
    /// Help & Feedback (BL-003): Ask and Feedback; `host` is set to this model at the end of init.
    let help = AppModel.makeHelp()
    /// Bumped when the diagnostics switch changes, so views reading `diagnosticsEnabled` update.
    var diagnosticsRevision = 0
    /// Safety monitor (D-065): whether Pause All Agents is on (the queue's switch, mirrored).
    var agentsPaused = false
    /// The highest risk flag of each task looked at so far (absent: none, or not read yet).
    var flaggedTasks: [UUID: RiskSeverity] = [:]
    @ObservationIgnored var scannedFlags: Set<UUID> = []
    /// High flags already notified, and when this launch began (only newer entries notify).
    @ObservationIgnored var announcedFlags: Set<String> = []
    @ObservationIgnored let launchedAt = Date()
    /// D-070: risky calls waiting for the owner, the mode and what was remembered (mirrored).
    var pendingApprovals: [RiskyCallRequest] = []
    var riskyMode: RiskyCallMode = .allowList
    var riskyRules: [RiskyCallRule] = []
    /// Recent status events for the monitor map's pulses (`recordPulse`).
    var mapPulses: [RecordedPulse] = []
    /// The Settings tab shown; set before opening Settings to land on one.
    var settingsTab = "models"
    /// SwiftUI's `openSettings`, handed over by the root view (AppKit's selector no longer opens it).
    var openSettings: (() -> Void)?

    private static let log = Logger(subsystem: "com.willdee.minions", category: "app")

    /// tel-build: this launch's telemetry folder; nil in a normal build.
    let telemetryFolder: URL?
    /// Spec §4: `Application Support/<bundle id>/Telemetry`.
    static func telemetryRoot() -> URL {
        URL.applicationSupportDirectory
            .appendingPathComponent(
                Bundle.main.bundleIdentifier ?? "dev.minions.app",
                isDirectory: true
            )
            .appendingPathComponent("Telemetry", isDirectory: true)
    }

    /// The version and, when the build recorded it, the git commit (`MinionsGitCommit`).
    static var versionLine: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "dev"
        guard let commit = info["MinionsGitCommit"] as? String, !commit.isEmpty else { return version }
        return version + " (" + commit + ")"
    }

    /// Spec §4: buffered records reach the files every second (and on quit).
    func flushTelemetry() async {
        guard telemetryFolder != nil else { return }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            DebugTelemetry.flush()
        }
    }

    init() {
        // tel-build (D-119): a telemetry build records from the first line; a normal build has
        // no recorder and this is nil.
        telemetryFolder = DebugTelemetry.start(root: Self.telemetryRoot())
        if let telemetryFolder {
            Self.log.info("debug telemetry recording to \(telemetryFolder.path, privacy: .public)")
            DebugTelemetry.record(
                TelemetryEvent("ui", "launched", fields: ["version": .string(Self.versionLine)])
            )
        }
        let root = Self.modelsRoot()
        // Always the MLX backend: with no model installed a task fails saying so (no stub replies
        // in the app). The default is the user's choice, else the pinned model, else the first.
        let real = MLXBackend(
            modelsRoot: root,
            defaultModel: UserDefaults.standard.string(forKey: Self.defaultModelKey)
        )
        mlx = real
        // D-101: external engines' API keys from the Keychain, by folder name.
        real.library.engineKeys = { name in
            guard let key = try? ExternalEngineSpec.credentialKey(folder: name),
                let secret = try? await KeychainCredentialStore().secret(for: key)
            else { return nil }
            return String(decoding: secret.bytes, as: UTF8.self)
        }
        let backend: any EngineBackend = real
        Self.log.info("models folder: \(root.path, privacy: .public)")
        setup = SetupModel(modelsRoot: root)
        let directory = MinionsStores.defaultDirectory()
        // p8-backup: a restore staged last session takes the data folder's place now, before
        // anything opens the database; what was there is kept beside it.
        // p8-reset: a reset asked for last session moves the data folder to the Trash first.
        do {
            if try Backup.applyPendingReset(dataDirectory: directory) != nil {
                restoreNotice = "MLX-Minions was reset. Your previous data is in the Trash."
            }
        } catch {
            restoreNotice = "The reset wasn't done: \(error.localizedDescription) Your data is unchanged."
        }
        do {
            let stamp = Date().formatted(
                .iso8601.year().month().day().time(includingFractionalSeconds: false)
            )
            .replacingOccurrences(of: ":", with: "")
            if let kept = try Backup.applyPendingRestore(dataDirectory: directory, stamp: stamp) {
                restoreNotice =
                    "Restored from the backup. Your previous data is kept in \(kept.lastPathComponent)."
            }
        } catch {
            restoreNotice =
                "The staged restore wasn't applied: \(error.localizedDescription) Your data is unchanged."
        }
        do {
            engine = MinionsEngine(
                backend: backend,
                stores: try MinionsStores.open(directory: directory),
                help: HelpRetriever(chunks: HelpCorpus.chunks)
            )
            Self.log.info("data folder open: \(directory.path, privacy: .public)")
        } catch {
            Self.log.error("data folder failed to open: \(error.localizedDescription, privacy: .public)")
            storeProblem =
                "MLX-Minions couldn't open its data folder, so nothing will be saved this session. "
                + error.localizedDescription
            do {
                engine = MinionsEngine(backend: backend, stores: try MinionsStores.inMemory())
            } catch {
                fatalError("MLX-Minions cannot create even a temporary store: \(error)")
            }
        }
        var loopOptions = AgentLoopOptions()
        loopOptions.live = live
        queue = engine.makeTaskQueue(options: loopOptions, approvals: AppModel.makeApprovals())
        observer = ObserverServer(status: engine.stores.status, recordings: engine.stores.recordings)
        let taskQueue = queue
        imageHealth = ImageHealthMonitor(
            runtime: engine.backend.sandbox,
            toolsets: engine.stores.toolsets,
            audit: engine.stores.audit,
            isIdle: { await taskQueue.runningCount == 0 }
        )
        setup.onInstalled = { [weak self] in await self?.refreshModels() }
        help.host = self
        notificationRouter.model = self
        UNUserNotificationCenter.current().delegate = notificationRouter
        queue.approvals?.onChange { [weak self] in Task { @MainActor in self?.approvalsChanged() } }
        approvalsChanged()
    }

    /// Where models live: `MINIONS_MODELS`, else `~/Library/Application Support/MLX-Minions/Models`.
    /// Not inside the data folder, so a scratch `MINIONS_DATA` doesn't mean a 5 GB download.
    static func modelsRoot(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let path = environment["MINIONS_MODELS"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return URL.applicationSupportDirectory
            .appendingPathComponent(MinionsStores.folderName, isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }

    // MARK: Models (RT-007, D-036)

    /// Reads the models folder, the default and the profiles again.
    func refreshModels() async {
        let previous = defaultModelID
        installedModels = await mlx.library.installed()
        var current = await mlx.library.defaultModelID()
        // No silent model switching (D-101 check): with no default chosen yet, the default is the
        // first folder, so a model added later (an external engine named "A…") would take over.
        // Keep the one in effect by choosing it now.
        if UserDefaults.standard.string(forKey: Self.defaultModelKey) == nil, let previous,
            previous != current,
            installedModels.contains(where: { $0.id == previous })
        {
            mlx.library.setDefault(previous)
            UserDefaults.standard.set(previous, forKey: Self.defaultModelKey)
            Self.log.info("default model kept: \(previous, privacy: .public)")
            current = previous
        }
        defaultModelID = current
        profiles = (try? await engine.stores.modelProfiles.profiles()) ?? profiles
        setup.defaultModel = defaultModelID
    }

    /// The model tasks use when their agent names none; for tasks not yet started.
    func setDefaultModel(_ id: String) async {
        mlx.library.setDefault(id)
        UserDefaults.standard.set(id, forKey: Self.defaultModelKey)
        Self.log.info("default model: \(id, privacy: .public)")
        await refreshModels()
    }

    func saveProfile(model id: String, type: TaskType, draft: ProfileDraft) async -> String? {
        do {
            let settings = try draft.settings()
            _ = try await engine.stores.modelProfiles.save(
                ModelProfile(model: id, taskType: type, settings: settings, note: draft.note)
            )
            await refreshModels()
            return nil
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
    }

    /// Once a minute: unload models idle past the limit (Settings ▸ Models), and refresh what
    /// is loaded. Runs for the life of the window.
    func unloadIdleModels() async {
        mlx.library.setIdleUnload(idleUnload.duration)
        while !Task.isCancelled {
            await mlx.library.unloadIdle()
            await refreshModels()
            try? await Task.sleep(for: .seconds(60))
        }
    }

    /// Puts the web settings into effect: the queue's web switch, then the backend's search
    /// choice. A refused address leaves the previous search in place and says why.
    func applyWebSettings() async {
        await queue.setWebAccess(web.enabled)
        await applyExit()
        let searxng: String? =
            switch web.effectiveSearch {
            case .duckDuckGo: nil
            case .managedSearXNG: "managed"
            case .ownSearXNG(let address): address
            }
        do {
            try await mlx.setSearch(searxng: searxng)
            searchProblem = nil
        } catch {
            if case .unavailable(let why) = error {
                searchProblem = why.prefix(1).uppercased() + why.dropFirst() + "."
            } else {
                searchProblem = "That search can't be used."
            }
        }
        Self.log.info(
            "web access \(self.web.enabled ? "on" : "off", privacy: .public), search \(self.web.effectiveSearch.kind.rawValue, privacy: .public), exit \(self.web.chosenExit.rawValue, privacy: .public)"
        )
    }

    /// Reads every task once, then follows the status outbox: an event moves the task's state at
    /// once and the task is read again from the store (an event carries no content, OB-001).
    /// Runs for the life of the window's `.task`; a failure is logged and the list stays as it was.
    func watchStatus() async {
        let stores = engine.stores
        do {
            let after = try await stores.status.latestSequence()
            tasks.replace(try await stores.tasks.tasks(state: nil, agentID: nil))
            for try await event in stores.status.subscribe(after: after) {
                tasks.apply(event)
                revisions[event.taskID, default: 0] += 1
                recordPulse(event)
                if let record = try await stores.tasks.task(id: event.taskID) {
                    tasks.upsert(record)
                    notifyIfNeeded(event, record)
                    await checkRiskFlags(taskID: record.id)
                    // Diagnostics (only while on): outcomes and reasons, never requests or answers.
                    if event.event == .finished {
                        Task { await watchTuning() }
                        let seconds = String(format: "%.1f s", record.usage.wallClockSeconds)
                        switch record.state {
                        case .failed:
                            help.note(
                                .error,
                                "task",
                                "failed after \(seconds): \(record.failureReason ?? "no reason")"
                            )
                        case .cancelled: help.note(.info, "task", "cancelled after \(seconds)")
                        default:
                            help.note(
                                .info,
                                "task",
                                "\(record.state.rawValue) in \(seconds), \(record.usage.toolCalls) tool calls"
                            )
                        }
                    }
                }
            }
        } catch is CancellationError {
        } catch {
            Self.log.error("status feed stopped: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Once per launch: tasks left running or queued become interrupted, then the queue starts.
    /// Nothing restarts itself: the queue only ever sees tasks created after recovery. If recovery
    /// fails the queue stays stopped, because it could not tell old queued tasks from new ones.
    func startUp() async {
        if notificationsOn && setup.isDone { await requestNotificationPermission() }
        await queue.setMaxConcurrent(tasksAtOnce)
        mlx.library.setParallel(generationsPerModel)
        mlx.library.setPromptCacheBytes(promptCacheGB << 30)
        mlx.library.setContextLimits(contextLimits)
        mlx.library.setDepthLoops(depthLoops)
        await refreshModels()
        do {
            let report = try await engine.recoverAtLaunch()
            Self.log.notice(
                "launch recovery: \(report.interruptedTasks.count) interrupted, \(report.artifacts.orphanBlobs) orphan files, \(report.sandboxesRemoved.count) leftover sandboxes removed"
            )
            if let skipped = report.sandboxSweepSkipped {
                Self.log.notice("leftover sandboxes not checked: \(skipped, privacy: .public)")
            }
            // BUG-01 (D-111): a pause before the quit still holds; the app shows it everywhere.
            agentsPaused = try await queue.restorePause()
            await queue.start()
            await applyWebSettings()
        } catch {
            Self.log.error("launch recovery failed: \(error.localizedDescription, privacy: .public)")
            if storeProblem == nil {
                storeProblem =
                    "MLX-Minions couldn't check its saved tasks, so no task will run this session. "
                    + error.localizedDescription
            }
        }
    }
}
