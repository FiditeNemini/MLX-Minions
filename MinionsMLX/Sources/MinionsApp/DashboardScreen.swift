import MinionsCore
import MinionsEngine
import MinionsPresentation
import SwiftUI

/// Dashboard (p6-dashboard, OB-004): what needs you, what is running, what finished, and whether
/// the model, sandbox and web are ready. Every task row opens it on the Tasks page.
struct DashboardScreen: View {
    @Environment(AppModel.self) private var model
    @State private var sandbox: SandboxAvailability?
    /// A quick-launch button's work in progress, and why the last one failed.
    @State private var starting: String?
    @State private var problem: [String: String] = [:]

    var body: some View {
        let dashboard = Dashboard(model.tasks, now: .now)
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 16, alignment: .top)], spacing: 16)
            {
                Widget(title: "Model", symbol: "cpu") {
                    Text(model.defaultModelID ?? "No model installed").font(.headline)
                    Text(
                        "\(model.installedModels.count) installed · \(model.installedModels.filter(\.isLoaded).count) loaded"
                    )
                    .foregroundStyle(.secondary)
                    Text("Today: \(dashboard.today.completed) done · \(dashboard.today.failed) failed")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if model.defaultModelID != nil, !model.installedModels.contains(where: \.isLoaded) {
                        launch("model", "Load Model", symbol: "memorychip") {
                            try await model.mlx.library.load()
                            await model.refreshModels()
                        }
                    }
                }
                .tweakTag("dashboard.model")

                Widget(title: "Waiting for you", symbol: "questionmark.bubble") {
                    TaskLinks(tasks: dashboard.waiting, empty: "Nothing is waiting for you.")
                }
                .tweakTag("dashboard.waiting")

                Widget(title: "Running and queued", symbol: "play.circle") {
                    TaskLinks(tasks: dashboard.active, empty: "Nothing is running.")
                }
                .tweakTag("dashboard.active")

                Widget(title: "Recently finished", symbol: "clock.arrow.circlepath") {
                    TaskLinks(tasks: dashboard.recent, empty: "No finished tasks yet.")
                }
                .tweakTag("dashboard.recent")

                Widget(title: "Sandbox", symbol: "shippingbox") {
                    switch sandbox {
                    case .available(let version):
                        Label("Ready (container \(version))", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    case .unavailable(let reason):
                        Label(reason, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    case nil:
                        ProgressView().controlSize(.small)
                    }
                    sandboxLaunch
                }
                .tweakTag("dashboard.sandbox")

                Widget(title: "Web", symbol: "globe") {
                    Label(
                        model.web.enabled ? "On" : "Off",
                        systemImage: model.web.enabled ? "checkmark.circle.fill" : "minus.circle"
                    )
                    .foregroundStyle(model.web.enabled ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                    Text("Search: \(model.web.search.kind.title)").foregroundStyle(.secondary)
                    if let problem = model.searchProblem {
                        Text(problem).font(.caption).foregroundStyle(.red)
                    }
                    if !model.web.enabled {
                        launch("web", "Turn On Web", symbol: "power") {
                            model.web.enabled = true
                            await model.applyWebSettings()
                        }
                    }
                    Button("Web Settings…", systemImage: "gearshape") {
                        model.settingsTab = "web"
                        model.openSettings?()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("dashboard.webSettings")
                }
                .tweakTag("dashboard.web")

                Widget(title: "Observer", symbol: Screen.observer.symbol) {
                    Label(
                        model.observerURL == nil ? "Off" : "On",
                        systemImage: model.observerURL == nil ? "minus.circle" : "checkmark.circle.fill"
                    )
                    .foregroundStyle(
                        model.observerURL == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.green)
                    )
                    if let url = model.observerURL {
                        Link(url.absoluteString, destination: url).font(.caption).lineLimit(1)
                    } else {
                        launch("observer", "Start Observer", symbol: "play.fill") {
                            if let why = await model.setObserver(true) { throw DashboardProblem(why) }
                        }
                    }
                }
                .tweakTag("dashboard.observer")
            }
            .padding(20)
        }
        .task { await refreshSandbox() }
        .onChange(of: model.setup.working) { _, working in
            if working == nil { Task { await refreshSandbox() } }
        }
        .accessibilityIdentifier("dashboard.page")
        .tweakTag("dashboard.page")
    }

    private func refreshSandbox() async {
        sandbox = await model.engine.backend.sandbox.availability()
        await model.setup.refresh()
    }

    /// UAT 26 Nov: start a stopped service from the dashboard. The container steps are the
    /// first-run checklist's own (same wording, same work), so both pages agree.
    @ViewBuilder private var sandboxLaunch: some View {
        let busy = model.setup.working != nil
        let problem =
            model.setup.problems[.containerService] ?? model.setup.problems[.sandboxImage]
        switch model.setup.container {
        case .notInstalled:
            Button("Get Apple Container…", systemImage: "arrow.down.circle") {
                model.setup.perform(.openInstaller)
            }
            .buttonStyle(.bordered).controlSize(.small)
        case .serviceStopped:
            launchButton("Start Container Service", symbol: "play.fill", busy: busy) {
                model.setup.perform(.startService)
            }
            .accessibilityIdentifier("dashboard.startContainer")
        case .imageMissing:
            launchButton("Download Sandbox Image", symbol: "arrow.down.circle", busy: busy) {
                model.setup.perform(.downloadImage)
            }
        case .ready, nil:
            EmptyView()
        }
        if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
    }

    /// A quick-launch button that runs `work`, shows a spinner while it runs and says why it failed.
    @ViewBuilder
    private func launch(
        _ key: String,
        _ title: String,
        symbol: String,
        work: @escaping @MainActor () async throws -> Void
    ) -> some View {
        launchButton(title, symbol: symbol, busy: starting == key) {
            starting = key
            problem[key] = nil
            Task {
                do { try await work() } catch {
                    problem[key] = (error as? LocalizedError)?.errorDescription ?? "\(error)"
                }
                starting = nil
            }
        }
        .accessibilityIdentifier("dashboard.launch.\(key)")
        if let why = problem[key] { Text(why).font(.caption).foregroundStyle(.red) }
    }

    private func launchButton(_ title: String, symbol: String, busy: Bool, action: @escaping () -> Void)
        -> some View
    {
        HStack(spacing: 6) {
            Button(title, systemImage: symbol, action: action)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(busy)
            if busy { ProgressView().controlSize(.small) }
        }
    }
}

private struct DashboardProblem: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

private struct Widget<Content: View>: View {
    static var minimumHeight: CGFloat { 96 }
    let title: String
    let symbol: String
    @ViewBuilder let content: Content

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                content
            }
            // UAT 23 Nov: every card the same minimum height, content at the top, so a row of
            // cards lines up (LazyVGrid doesn't equalise row heights).
            .frame(maxWidth: .infinity, minHeight: Self.minimumHeight, alignment: .topLeading)
            .padding(4)
        } label: {
            Label(title, systemImage: symbol).font(.headline)
        }
        .accessibilityIdentifier("dashboard.widget.\(title)")
    }
}

/// Tasks as rows that open the task on the Tasks page.
private struct TaskLinks: View {
    @Environment(AppModel.self) private var model
    let tasks: [TaskRecord]
    let empty: String

    var body: some View {
        if tasks.isEmpty {
            Text(empty).foregroundStyle(.secondary)
        } else {
            ForEach(tasks.prefix(6)) { task in
                Button {
                    model.selectedTaskID = task.id
                    model.screen = .tasks
                } label: {
                    HStack(spacing: 6) {
                        StateBadge(state: task.state).labelStyle(.iconOnly)
                        Text(task.request).lineLimit(1)
                        Spacer(minLength: 0)
                        Text(task.updatedAt, style: .relative)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .monospacedDigit()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open in Tasks")
            }
        }
    }
}
