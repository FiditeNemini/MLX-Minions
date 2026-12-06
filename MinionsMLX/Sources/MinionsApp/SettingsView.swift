import MinionsEngine
import MinionsPresentation
import SwiftUI

/// Settings (p6-settings): Web (the app-wide switch and the search choice), Sandbox (is Apple
/// Container ready), Appearance (theme).
struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        // The Tweakbench tag goes on each tab's content, before .tag/.tabItem: wrapped after
        // them, Tweakbench's view hid the tab's label and tag from the TabView (UAT 30 Nov: the
        // toolbar showed six blank buttons).
        TabView(selection: $model.settingsTab) {
            ModelsSettingsTab()
                .tweakTag("settings.models")
                .tag("models")
                .tabItem { Label("Models", systemImage: "cpu") }
            WebSettingsTab()
                .tweakTag("settings.web")
                .tag("web")
                .tabItem { Label("Web", systemImage: "globe") }
            SandboxSettingsTab()
                .tweakTag("settings.sandbox")
                .tag("sandbox")
                .tabItem { Label("Sandbox", systemImage: "shippingbox") }
            AppearanceSettingsTab()
                .tweakTag("settings.appearance")
                .tag("appearance")
                .tabItem { Label("Appearance", systemImage: "paintpalette") }
            NotificationsSettingsTab()
                .tweakTag("settings.notifications")
                .tag("notifications")
                .tabItem { Label("Notifications", systemImage: "bell") }
            EditorsSettingsTab()
                .tweakTag("settings.editors")
                .tabItem { Label("Editors", systemImage: "hammer") }
            DiagnosticsSettingsTab()
                .tweakTag("settings.diagnostics")
                .tag("diagnostics")
                .tabItem { Label("Diagnostics", systemImage: "stethoscope") }
        }
        // Resizable (UAT 23 Nov): a sensible minimum, room to grow.
        .frame(
            minWidth: 680,
            idealWidth: 760,
            maxWidth: .infinity,
            minHeight: 520,
            idealHeight: 640,
            maxHeight: .infinity
        )
        .resizableWindow()
        .appTheme(model.theme)
        .tweakTag("settings.page")
    }
}

/// ST-004: web access is off until switched on here; then a task still needs its own Web grant.
private struct WebSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var address = ""

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Toggle("Let agents use the web", isOn: $model.web.enabled)
                    .accessibilityIdentifier("settings.web.enabled")
                    .tweakTag("settings.web.enabled")
                Text(
                    "Only tasks you give the Web grant can search and read pages, and only through the app's filtering proxy: public web addresses, nothing on this Mac or your network. Every request is in the audit trail."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Section("Search") {
                Picker(
                    "Search with",
                    selection: Binding(get: { model.web.search.kind }, set: { model.web.setKind($0) })
                ) {
                    ForEach(WebSettings.SearchKind.allCases) { kind in Text(kind.title).tag(kind) }
                }
                .accessibilityIdentifier("settings.web.search")
                .tweakTag("settings.web.search")
                Text(model.web.search.kind.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if model.web.search.kind == .ownSearXNG {
                    HStack {
                        TextField("Address", text: $address, prompt: Text("http://127.0.0.1:8888"))
                            .onSubmit { model.web.setAddress(address) }
                            .accessibilityIdentifier("settings.web.address")
                        Button("Use") { model.web.setAddress(address) }
                            .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    .tweakTag("settings.web.address")
                }
                if let problem = model.searchProblem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("settings.web.problem")
                }
                if model.web.routesThroughVPN, model.web.search.kind != .duckDuckGo {
                    Text("With the VPN exit, search uses DuckDuckGo through it: SearXNG would go around it.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            // p8-exits (ST-005, D-050, D-054): app-wide.
            ExitSettingsSection()
        }
        .formStyle(.grouped)
        .onAppear {
            address = model.web.lastAddress
        }
        .onChange(of: model.web) { Task { await model.applyWebSettings() } }
    }
}

/// ST-001: is the sandbox runtime there and running.
private struct SandboxSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var status: SandboxAvailability?
    @State private var checking = false

    var body: some View {
        Form {
            RiskyCallsSettingsSection()
            Section("Apple Container") {
                LabeledContent("Runtime", value: model.engine.capabilities.sandboxRuntime)
                HStack {
                    switch status {
                    case .available(let version):
                        Label("Ready (container \(version))", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    case .unavailable(let reason):
                        Label(reason, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    case nil:
                        ProgressView().controlSize(.small)
                    }
                    Spacer()
                    Button("Check Again") { Task { await check() } }
                        .disabled(checking)
                }
                .accessibilityIdentifier("settings.sandbox.status")
                .tweakTag("settings.sandbox.status")
                Text(
                    "Tasks with the Sandbox grant run commands in their own offline container: no network, no access to your files except the copy it is given. If the container service is stopped, start it with `container system start` in Terminal."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            ImageHealthSection()
        }
        .formStyle(.grouped)
        .task { await check() }
    }

    private func check() async {
        checking = true
        status = await model.engine.backend.sandbox.availability()
        checking = false
    }
}

/// p8-notifications (OB-005).
private struct NotificationsSettingsTab: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let _ = model.notificationsRevision
        Form {
            Section("Notifications") {
                Toggle(
                    "Tell me when a task needs me or ends",
                    isOn: Binding(get: { model.notificationsOn }, set: { model.setNotifications($0) })
                )
                .accessibilityIdentifier("settings.notifications.enable")
                Text(
                    "While MLX-Minions isn't the front app, a notification says when a task asks you something, finishes or fails. Subtasks and tasks you cancel stay quiet. Click one to open the task. macOS asks once for permission; System Settings ▸ Notifications can change it later."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
    }
}

/// D-110: Xcode (or another ACP editor) uses this app's agents and loaded models.
private struct EditorsSettingsTab: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            Section("Editors") {
                Toggle(
                    "Let Xcode and other editors use MLX-Minions",
                    isOn: Binding(
                        get: { model.editorsServer != nil },
                        set: { on in Task { await model.setEditors(on) } }
                    )
                )
                .accessibilityIdentifier("settings.editors.enable")
                Text(
                    "An editor that supports the Agent Client Protocol (Xcode's coding assistant, for example) talks to your agents here, on the models this app has loaded. Its tasks appear on the Tasks page under the Xcode project. Agents read the project and propose changes; the editor asks you before each file is written. Only programs running as you on this Mac can connect."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                if let problem = model.editorsProblem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }
            Section("Set up Xcode") {
                LabeledContent("Executable") {
                    Text(model.editorExecutable).textSelection(.enabled).font(.callout.monospaced())
                }
                LabeledContent("Arguments") {
                    Text("acp   --app").textSelection(.enabled).font(.callout.monospaced())
                }
                Text(
                    "In Xcode's agent settings choose Add an ACP Agent, paste the executable and add the arguments one per row. For the whole Xcode & Swift team, also add --agent and Xcode Lead."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
    }
}

/// Diagnostics & feedback (BL-003): off by default; turning it off forgets what was collected.
private struct DiagnosticsSettingsTab: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let _ = model.diagnosticsRevision
        Form {
            Section("Diagnostics & feedback") {
                Toggle(
                    "Enable diagnostics",
                    isOn: Binding(get: { model.diagnosticsEnabled }, set: { model.setDiagnostics($0) })
                )
                .accessibilityIdentifier("settings.diagnostics.enable")
                .tweakTag("settings.diagnostics.enable")
                Text(
                    "While on, MLX-Minions keeps the last 200 task outcomes and errors in memory (never prompts, answers or file names) and Help ▸ Feedback can run local checks. Nothing is sent anywhere: you review a report and send it yourself. Turning this off forgets everything collected."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
    }
}

private struct AppearanceSettingsTab: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var outcome: String?

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Theme") {
                ThemePicker(themes: model.themes.themes, selection: $model.themeID)
                    .tweakTag("settings.appearance.picker")
            }
            Section {
                HStack {
                    Button("Open Themes Folder", systemImage: "folder") { model.openThemesFolder() }
                        .accessibilityIdentifier("settings.appearance.openFolder")
                    Button(
                        "Duplicate \u{201C}\(model.theme.spec.name)\u{201D}",
                        systemImage: "plus.square.on.square"
                    ) {
                        outcome = model.duplicateTheme(model.theme.spec)
                    }
                    .help("Copy the selected theme into the Themes folder as a file you can edit")
                    .accessibilityIdentifier("settings.appearance.duplicate")
                    Button("Edit…", systemImage: "slider.horizontal.below.square.and.square.filled") {
                        outcome = model.beginEditing(model.theme.spec)
                        if model.editingTheme != nil { openWindow(id: "theme-editor") }
                    }
                    .help("Edit the selected theme on a mock of the app (a built-in theme is copied first)")
                    .accessibilityIdentifier("settings.appearance.edit")
                    Spacer()
                    Button("Reload", systemImage: "arrow.clockwise") {
                        model.reloadThemes()
                        outcome = "Reloaded: \(model.themes.themes.count) themes."
                    }
                    .accessibilityIdentifier("settings.appearance.reload")
                }
                .tweakTag("settings.appearance.actions")
                Text(
                    "A theme is a small JSON file of colours, fonts and corner radius. Put your own in the Themes folder (Duplicate makes a starting copy), edit it in any text editor, then press Reload. Help ▸ Ask can explain the format."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                if let outcome {
                    Text(outcome).font(.callout).accessibilityIdentifier("settings.appearance.outcome")
                }
                ForEach(model.themes.problems, id: \.fileName) { problem in
                    Label(
                        "\(problem.fileName): \(problem.message)",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.callout)
                    .foregroundStyle(.orange)
                }
            } header: {
                Text("Your themes")
            }
        }
        .formStyle(.grouped)
        .onAppear { model.reloadThemes() }
    }
}
