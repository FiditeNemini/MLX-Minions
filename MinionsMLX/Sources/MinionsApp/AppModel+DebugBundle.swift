import Foundation
import MinionsCore
import MinionsPresentation
import MinionsTelemetry
import UserNotifications

// tel-bundle (debug-telemetry spec §5, D-120): Help ▸ Export Debug Bundle (⌥⌘D), in a telemetry
// build only. The zip goes to the Desktop with the recorded
// launches plus what the app adds: system.json (the diagnostics checks), settings.json (agents and
// this build's preferences), audit.jsonl (the audit log with its hash chain). Not redacted: the
// Log Reader exports a redacted copy.

extension AppModel {
    var canExportDebugBundle: Bool { telemetryFolder != nil }

    /// Writes the bundle and says where, or why not.
    func exportDebugBundle() async -> String {
        guard canExportDebugBundle else { return "This isn't a telemetry build." }
        DebugTelemetry.record(TelemetryEvent("ui", "export_debug_bundle"))
        let extras = await debugBundleExtras()
        let info = DebugBundleInfo(
            version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev",
            build: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "dev",
            gitSHA: Bundle.main.infoDictionary?["MinionsGitCommit"] as? String ?? "unknown",
            macOS: ProcessInfo.processInfo.operatingSystemVersionString,
            chip: Self.chipName()
        )
        let root = Self.telemetryRoot()
        let desktop = URL.desktopDirectory
        do {
            let zip = try await Task.detached {
                try DebugTelemetry.exportBundle(
                    telemetryRoot: root,
                    extras: extras,
                    info: info,
                    destination: desktop
                )
            }.value
            guard let zip else { return "This isn't a telemetry build." }
            let bytes = (try? FileManager.default.attributesOfItem(atPath: zip.path)[.size] as? Int) ?? 0
            let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
            let message =
                "Debug bundle saved to Desktop (\(size)): \(zip.lastPathComponent). It contains unredacted prompts and file paths."
            await Self.notifyDebugBundle(title: "Debug bundle saved", message)
            return message
        } catch {
            // D-127: the Diagnostics page that showed this is gone; the menu command says it here.
            let message = "The debug bundle wasn't saved: \(error.localizedDescription)"
            await Self.notifyDebugBundle(title: "Debug bundle not saved", message)
            return message
        }
    }

    private static func notifyDebugBundle(title: String, _ body: String) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(
                identifier: "debug-bundle-\(UUID().uuidString)",
                content: content,
                trigger: nil
            )
        )
    }

    private func debugBundleExtras() async -> [String: Data] {
        var extras: [String: Data] = [:]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601

        // system.json: the same checks as Diagnostics.
        let sections = DiagnosticsCollector.collect(await diagnosticsContext(log: help.diagnosticsLog))
        let system: [[String: Any]] = sections.map { section in
            [
                "id": section.id, "title": section.title,
                "items": section.items.map {
                    ["key": $0.key, "value": $0.value, "status": String(describing: $0.status)]
                },
            ]
        }
        extras["system.json"] = try? JSONSerialization.data(
            withJSONObject: system,
            options: [.prettyPrinted, .sortedKeys]
        )

        // settings.json: agents and this build's preferences (secrets live in the Keychain, not here).
        var settings: [String: Any] = [:]
        if let agents = try? await engine.stores.agents.agents(),
            let data = try? encoder.encode(agents),
            let json = try? JSONSerialization.jsonObject(with: data)
        {
            settings["agents"] = json
        }
        if let id = Bundle.main.bundleIdentifier,
            let defaults = UserDefaults.standard.persistentDomain(forName: id)
        {
            settings["preferences"] = defaults.mapValues { value -> Any in
                JSONSerialization.isValidJSONObject([value]) ? value : String(describing: value)
            }
        }
        extras["settings.json"] = try? JSONSerialization.data(
            withJSONObject: settings,
            options: [.prettyPrinted, .sortedKeys]
        )

        // audit.jsonl: the audit log, oldest first, so its hash chain can be checked.
        if let entries = try? await engine.stores.audit.entries(matching: .all, before: nil, limit: 100_000) {
            let line = JSONEncoder()
            line.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            line.dateEncodingStrategy = .iso8601
            let lines = entries.sorted { $0.sequence < $1.sequence }.compactMap { entry in
                (try? line.encode(entry)).map { String(decoding: $0, as: UTF8.self) }
            }
            extras["audit.jsonl"] = Data((lines.joined(separator: "\n") + "\n").utf8)
        }
        return extras.compactMapValues { $0 }
    }

    private static func chipName() -> String {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        guard size > 0 else { return "unknown" }
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0)
        return String(cString: buffer)
    }
}
