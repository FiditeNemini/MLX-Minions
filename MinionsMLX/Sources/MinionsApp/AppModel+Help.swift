import AppKit
import Foundation
import MinionsCore
import MinionsEngine
import MinionsMLX
import MinionsPresentation
import MinionsStore

/// Help & Feedback (template help-feedback v1.1.0, BL-003): Ask answers from the bundled docs on
/// the default model; Feedback builds a redacted report the user reviews and sends themselves.
extension AppModel: HelpHost {
    static let diagnosticsKey = "help.diagnostics"
    /// D-008: where Email… addresses a report (in the user's own mail app; never sent by us).
    static let feedbackAddress = "mlx-minions@willdee.net"

    static func makeHelp() -> HelpCenter {
        let help = HelpCenter(
            product: HelpProduct(
                name: "MLX-Minions",
                summary:
                    "a Mac app that runs local AI agents on an on-device MLX model, with tools run in offline Apple Container sandboxes, file changes applied only after review, and web access only when granted",
                modelName: "default model",
                starters: [
                    "How do I start a task?",
                    "How do I let an agent run code?",
                    "How do I apply the files a task changed?",
                    "How do I let an agent use the web?",
                    "How do I use another model?",
                ]
            )
        )
        help.feedbackAddress = feedbackAddress
        return help
    }

    var canChat: Bool { !installedModels.isEmpty }

    var diagnosticsEnabled: Bool { UserDefaults.standard.bool(forKey: Self.diagnosticsKey) }

    func setDiagnostics(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.diagnosticsKey)
        if !on { help.forgetDiagnostics() }
        diagnosticsRevision += 1
        help.diagnosticsTick += 1
    }

    /// Never prompts, answers or file names.
    func helpAppState() -> String {
        let summary = tasks.summary
        return
            "Default model: \(defaultModelID ?? "none installed"). Models installed: \(installedModels.count). "
            + "Tasks running \(summary.running), queued \(summary.queued), waiting \(summary.waiting). "
            + "Web access \(web.enabled ? "on" : "off"). Tasks at once \(tasksAtOnce)."
    }

    func helpChat(
        _ messages: [HelpMessage],
        maxTokens: Int,
        temperature: Float,
        status: @escaping @MainActor (String) -> Void,
        onText: @escaping @MainActor (String) -> Void
    ) async throws -> String {
        let request = GenerationRequest(
            messages: messages.map { message in
                let role: ChatMessage.Role =
                    switch message.role {
                    case .system: .system
                    case .user: .user
                    case .assistant: .assistant
                    }
                return ChatMessage(role: role, content: message.content)
            },
            maxTokens: maxTokens,
            temperature: Double(temperature),
            enableThinking: false
        )
        if !installedModels.contains(where: \.isLoaded) { status("Loading the language model…") }
        var text = ""
        for try await event in engine.backend.model.generate(request) {
            try Task.checkCancellation()
            switch event {
            case .waitingForModel: status("Waiting for the model (tasks are using it)…")
            case .text(let piece):
                if text.isEmpty { status("") }
                text += piece
                onText(text)
            case .reasoning, .toolCall, .malformedToolCall, .finished: break
            }
        }
        return text
    }

    func diagnosticsContext(log: DiagnosticsLog) async -> DiagnosticsContext {
        let caps = engine.capabilities
        let root = Self.modelsRoot()
        var models = DiagnosticSection(
            id: "models",
            title: "Models",
            items: [],
            note: "the models folder's models and sizes"
        )
        if installedModels.isEmpty {
            models.items.append(.init("Installed", "none — Setup downloads one", status: .fail))
        }
        for entry in installedModels {
            models.items.append(
                .init(
                    entry.id,
                    ByteCountFormatter.string(fromByteCount: entry.sizeBytes, countStyle: .file)
                        + (entry.isLoaded ? " · loaded" : " · not loaded")
                        + (entry.id == defaultModelID ? " · default" : ""),
                    status: .ok
                )
            )
        }
        var sandbox = DiagnosticSection(
            id: "sandbox",
            title: "Sandbox",
            items: [],
            note: "whether Apple Container is ready"
        )
        switch await engine.backend.sandbox.availability() {
        case .available(let version):
            sandbox.items.append(.init("Apple Container", "ready (\(version))", status: .ok))
        case .unavailable(let reason): sandbox.items.append(.init("Apple Container", reason, status: .warn))
        }
        return DiagnosticsContext(
            appVersion: HelpCenter.appVersion,
            backendName: caps.backend,
            capabilities: caps.tools,
            folders: [
                ("Models folder", root, true),
                ("Data folder", MinionsStores.defaultDirectory(), true),
            ],
            settings: [
                ("Theme", theme.spec.name),
                ("Web access", web.enabled ? "on" : "off"),
                ("Tasks at once", String(tasksAtOnce)),
                ("Generations at once per model", String(generationsPerModel)),
                ("Unload idle models", idleUnload.title),
            ] + telemetryDiagnostics,
            log: log,
            extraSections: [models, sandbox, await recentProblems()],
            minimumMemoryGB: 16,
            minimumFreeGB: 10
        )
    }

    /// BUG-07 (Track A): the pause switch, the queue, the newest audit errors by code and the
    /// latest benchmark, so the report no longer says "no problems" while work is blocked.
    func recentProblems() async -> DiagnosticSection {
        let entries = (try? await engine.stores.audit.entries(matching: .all, before: nil, limit: 200)) ?? []
        let summary = tasks.summary
        return ActivityDigest.section(
            entries: entries,
            pausedSince: queue.pauseGate.pausedSince,
            paused: agentsPaused,
            queue: .init(queued: summary.queued, running: summary.running),
            bench: savedBenchmarks().first?.report
        )
    }

    /// Spec §3.4: a telemetry build says so on the Diagnostics page; a normal build adds nothing.
    var telemetryDiagnostics: [(String, String)] {
        guard telemetryFolder != nil else { return [] }
        return [("Telemetry", "ON (build \(Self.versionLine))")]
    }

    func redactorPlaceholders() -> [(String, String)] {
        [
            (Self.modelsRoot().path, "<models>"),
            (MinionsStores.defaultDirectory().path, "<data>"),
        ]
    }

    func openDiagnosticsSettings() {
        settingsTab = "diagnostics"
        openSettings?()
    }
}

// D-099: Feedback the user shares with the Improver (one report at a time, by a button).
extension AppModel {
    func shareWithImprover(kind: String, text: String) async -> String? {
        do {
            try await engine.stores.memory.addFeedback(FeedbackNote(kind: kind, text: text))
            return nil
        } catch {
            return AppModel.message(error)
        }
    }

    func improverFeedback() async -> [FeedbackNote] {
        (try? await engine.stores.memory.feedback(limit: 50)) ?? []
    }

    func removeImproverFeedback(_ id: UUID) async {
        do { try await engine.stores.memory.deleteFeedback(id: id) } catch {
            report(error, doing: "remove the shared report")
        }
    }
}
