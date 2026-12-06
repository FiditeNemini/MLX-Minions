import MinionsPresentation
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var model = model
        // One fixed modifier chain for every theme (theme template): only the sidebar's content
        // depends on whether the theme is Native.
        NavigationSplitView {
            // UI pass 5 Dec: the telemetry label sits in the sidebar's own stack. As an empty
            // `.safeAreaInset` in normal builds (D-122) it pushed the themed rows to the bottom.
            VStack(spacing: 0) {
                #if MINIONS_DEBUG_TELEMETRY
                    if model.telemetryFolder != nil {
                        Label("Telemetry build", systemImage: "record.circle")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.orange.opacity(0.35), in: .rect(cornerRadius: 6))
                            .padding(.horizontal, 10)
                            .padding(.bottom, 4)
                            .accessibilityIdentifier("sidebar.telemetry")
                            .tweakTag("sidebar.telemetry")
                    }
                #endif
                if model.theme.isNative {
                    List(
                        selection: Binding<Screen?>(
                            get: { model.screen },
                            set: { if let s = $0 { model.screen = s } }
                        )
                    ) {
                        ForEach(Screen.sections, id: \.self) { section in
                            Section(section) {
                                ForEach(Screen.allCases.filter { $0.section == section }) { screen in
                                    Label(screen.title, systemImage: screen.symbol).tag(screen)
                                }
                            }
                        }
                    }
                } else {
                    ThemedSidebar(selection: $model.screen)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .navigationSplitViewColumnWidth(min: 190, ideal: 210)
            .tweakTag("sidebar.list")
        } detail: {
            // A plain stack, not `.safeAreaInset`: pages built on split views (Tasks, Artifacts)
            // ignore the inset, so the banner covered their top row.
            VStack(spacing: 0) {
                ApprovalBanner()
                RootBanners()
                page.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationTitle(model.screen.title)
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    model.screen = .tasks
                    model.composing = true
                } label: {
                    Label("New Task", systemImage: "square.and.pencil")
                }
                .keyboardShortcut("n", modifiers: .command)
                .help("Start a new task (⌘N)")
                .tweakTag("toolbar.newTask")
            }
            ToolbarItem(placement: .status) {
                ModelPill()
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    openWindow(id: "safety-monitor")
                } label: {
                    Label(
                        model.agentsPaused ? "Safety Monitor (agents paused)" : "Safety Monitor",
                        systemImage: model.agentsPaused
                            ? "pause.circle.fill" : "eye.trianglebadge.exclamationmark"
                    )
                }
                .help(
                    model.agentsPaused
                        ? "All agents are paused: open the Safety Monitor (⌥⌘M)"
                        : "Watch what agents are doing, in full (⌥⌘M)"
                )
                .tweakTag("toolbar.safetyMonitor")
            }
        }
        .appTheme(model.theme)
        .onAppear {
            let action = openSettings
            model.openSettings = { action() }
        }
    }
}

extension RootView {
    @ViewBuilder fileprivate var page: some View {
        switch model.screen {
        case .tasks: TasksScreen()
        case .agents: AgentsScreen()
        case .dashboard: DashboardScreen()
        case .setup: SetupScreen()
        case .artifacts: ArtifactsScreen()
        case .messages: MessagesScreen()
        case .audit: AuditScreen()
        case .toolsets: ToolsetsScreen()
        case .templates: TemplatesScreen()
        case .skills: SkillsScreen()
        case .tuning: TuningScreen()
        case .observer: ObserverScreen()
        case .backup: BackupScreen()
        case .schedules: SchedulesScreen()
        case .benchmarks: BenchmarksScreen()
        case .help: HelpView().environment(model.help).tweakTag("help.page")
        }
    }
}

#if MINIONS_DEBUG_TELEMETRY
    /// tel-build (spec §3.4): shown on every page of a telemetry build, which records content.
    private struct TelemetryBanner: View {
        var body: some View {
            Label(
                "Debug telemetry build: records prompts, tool data and file paths. Not for normal use.",
                systemImage: "record.circle"
            )
            .font(.callout.weight(.semibold))
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.35))
            .accessibilityIdentifier("root.banner.telemetry")
            .tweakTag("root.banner.telemetry")
        }
    }
#endif

/// Problems the whole app shares: the data folder couldn't open; no model is loaded (OP-001).
private struct RootBanners: View {
    @Environment(AppModel.self) private var model

    private var pausedText: String {
        let since =
            model.queue.pauseGate.pausedSince.map {
                " since " + $0.formatted(date: .omitted, time: .shortened)
            } ?? ""
        return
            "All agents are paused\(since). Queued tasks wait and running ones hold their tool calls until you resume."
    }

    var body: some View {
        VStack(spacing: 0) {
            // tel-build (spec §3.4): a telemetry build always says what it records.
            #if MINIONS_DEBUG_TELEMETRY
                if model.telemetryFolder != nil { TelemetryBanner() }
            #endif
            if let problem = model.storeProblem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.red.opacity(0.15))
                    .tweakTag("root.banner.storeProblem")
            }
            // BUG-01 (D-111): a pause blocks all work and outlives a quit, so every page says so.
            if model.agentsPaused {
                HStack {
                    Label(
                        pausedText,
                        systemImage: "pause.circle.fill"
                    )
                    Spacer()
                    Button("Resume Agents") { model.setAgentsPaused(false) }
                        .accessibilityIdentifier("root.banner.paused.resume")
                }
                .font(.callout)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.18))
                .accessibilityIdentifier("root.banner.paused")
                .tweakTag("root.banner.paused")
            }
            if let notice = model.restoreNotice {
                HStack {
                    Label(notice, systemImage: "clock.arrow.circlepath")
                    Spacer()
                    if notice.hasPrefix("MLX-Minions was reset") {
                        Button("Add Starter Content") {
                            Task {
                                _ = await model.addStarterContent()
                                model.restoreNotice = nil
                            }
                        }
                    }
                    Button("OK") { model.restoreNotice = nil }
                }
                .font(.callout)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.blue.opacity(0.12))
                .tweakTag("root.banner.restore")
            }
            if model.installedModels.isEmpty, model.screen != .setup {
                HStack {
                    Label(
                        "No model is installed, so tasks can't run yet.",
                        systemImage: "cpu"
                    )
                    Spacer()
                    Button("Set Up…") { model.screen = .setup }
                        .accessibilityIdentifier("root.banner.noModel.setUp")
                }
                .font(.callout)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.orange.opacity(0.15))
                .tweakTag("root.banner.noModel")
            }
        }
    }
}

/// The toolbar's model status: which model, and what the queue is doing (D-013).
/// UI pass 5 Dec (user): also a menu to choose the default model. Choosing is the user's own
/// action (no silent switching): it applies to tasks not yet started whose agent names no model.
struct ModelPill: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let summary = model.tasks.summary
        let busy = summary.running > 0 || model.bench.isRunning || model.tuning.isRunning
        Menu {
            Section("Default Model") {
                ForEach(model.installedModels, id: \.id) { entry in
                    Toggle(
                        isOn: Binding(
                            get: { entry.id == model.defaultModelID },
                            set: { if $0 { Task { await model.setDefaultModel(entry.id) } } }
                        )
                    ) {
                        Text(entry.id)
                        if entry.isLoaded { Text("Loaded") }
                    }
                    .accessibilityIdentifier("toolbar.modelPill.model.\(entry.id)")
                }
            }
            if model.installedModels.isEmpty {
                Text("No models installed")
            }
            Divider()
            Button("Models Settings…") {
                model.settingsTab = "models"
                model.openSettings?()
            }
        } label: {
            Label {
                Text(
                    summary.pill(
                        model: model.defaultModelID ?? "no model",
                        busyWith: model.bench.isRunning
                            ? "benchmarking" : model.tuning.isRunning ? "tuning" : nil
                    )
                )
                .monospacedDigit()
            } icon: {
                Image(systemName: busy ? "cpu.fill" : "cpu")
                    .foregroundStyle(busy ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            }
            .labelStyle(.titleAndIcon)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.visible)
        .fixedSize()
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .background(.quaternary, in: Capsule())
        .contentShape(Capsule())
        .help(
            "The default model and the task queue. Click to choose the model new tasks use when their agent names none."
        )
        .accessibilityIdentifier("toolbar.modelPill")
        .tweakTag("toolbar.modelPill")
    }
}
