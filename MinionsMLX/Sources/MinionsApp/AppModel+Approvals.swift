import AppKit
import Foundation
import MinionsCore
import MinionsEngine
import MinionsPresentation
import SwiftUI
import UserNotifications

/// D-070: the owner's mode for risky tool calls (Settings ▸ Sandbox), remembered approvals, and
/// the calls waiting for an answer (a banner in the main window and the Safety Monitor, plus a
/// notification). The engine waits; this only shows and answers.
extension AppModel {
    static let riskyModeKey = "safety.riskyCallMode"
    static let riskyRulesKey = "safety.riskyCallRules"

    /// Built before the queue, from what was saved; "ask and remember" the first time.
    static func makeApprovals() -> RiskyCallApprovals {
        let defaults = UserDefaults.standard
        let mode = defaults.string(forKey: riskyModeKey).flatMap(RiskyCallMode.init(rawValue:)) ?? .allowList
        let rules =
            defaults.data(forKey: riskyRulesKey).flatMap {
                try? JSONDecoder().decode([RiskyCallRule].self, from: $0)
            }
            ?? []
        return RiskyCallApprovals(mode: mode, rules: rules)
    }

    var approvals: RiskyCallApprovals? { queue.approvals }

    /// Mirrors the engine's state, saves mode and rules, and announces new requests.
    func approvalsChanged() {
        guard let approvals else { return }
        let pending = approvals.pending
        let fresh = pending.filter { request in !pendingApprovals.contains { $0.id == request.id } }
        pendingApprovals = pending
        riskyMode = approvals.mode
        riskyRules = approvals.rules
        UserDefaults.standard.set(riskyMode.rawValue, forKey: Self.riskyModeKey)
        if let data = try? JSONEncoder().encode(riskyRules) {
            UserDefaults.standard.set(data, forKey: Self.riskyRulesKey)
        }
        for request in fresh { notifyApproval(request) }
    }

    func setRiskyMode(_ mode: RiskyCallMode) { approvals?.setMode(mode) }
    func removeRiskyRule(_ id: String) { approvals?.removeRule(id: id) }
    func answer(_ request: RiskyCallRequest, _ decision: RiskyCallDecision) {
        approvals?.resolve(request.id, decision)
    }

    private func notifyApproval(_ request: RiskyCallRequest) {
        guard notificationsOn else { return }
        let content = UNMutableNotificationContent()
        content.title = "\(request.agentName) is waiting for your approval"
        content.body = MonitorText.terminalSafe(
            request.unapproved.map { "\($0.token): \($0.reason)" }.joined(separator: "; "),
            limit: 200
        )
        content.sound = .default
        content.userInfo = ["task": request.taskID.uuidString]
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(
                identifier: "approval-\(request.id.uuidString)",
                content: content,
                trigger: nil
            )
        )
    }
}

/// Risky calls waiting for the owner: what, why, and Deny / Allow Once / Always Allow.
struct ApprovalBanner: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        if !model.pendingApprovals.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(model.pendingApprovals) { request in
                    ApprovalRow(request: request, remember: model.riskyMode == .allowList)
                }
            }
            .padding(12)
            .background(theme.well, in: RoundedRectangle(cornerRadius: theme.cornerRadius))
            .overlay(RoundedRectangle(cornerRadius: theme.cornerRadius).strokeBorder(.orange.opacity(0.7)))
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .tweakTag("approvals.banner")
        }
    }
}

private struct ApprovalRow: View {
    @Environment(AppModel.self) private var model
    let request: RiskyCallRequest
    let remember: Bool

    private var command: String {
        guard let data = request.argumentsJSON.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return request.argumentsJSON }
        if let command = object["command"] as? String { return command }
        if let path = object["path"] as? String { return "write " + path }
        return request.argumentsJSON
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text(verbatim: "\(request.agentName) wants to run a risky command")
                    .font(.callout.weight(.semibold))
            } icon: {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
            }
            Text(verbatim: MonitorText.terminalSafe(command, limit: 600))
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .lineLimit(4)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: request.unapproved.map { "\($0.token) — \($0.reason)" }.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            HStack {
                Button("Open Task") { model.openTask(request.taskID) }
                Spacer()
                Button("Deny", role: .destructive) { model.answer(request, .deny) }
                    .keyboardShortcut(.cancelAction)
                Button("Allow Once") { model.answer(request, .allowOnce) }
                if remember {
                    Button("Always Allow \(request.unapproved.map(\.token).joined(separator: ", "))") {
                        model.answer(request, .allowAlways)
                    }
                    .help("Remember this for \(request.agentName); you can remove it in Settings ▸ Sandbox")
                }
            }
            .controlSize(.small)
        }
        .tweakTag("approvals.row")
    }
}

/// Settings ▸ Sandbox: the mode, and what has been remembered.
struct RiskyCallsSettingsSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Section {
            Picker(
                "When an agent runs a risky command",
                selection: Binding(get: { model.riskyMode }, set: { model.setRiskyMode($0) })
            ) {
                ForEach(RiskyCallMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .tweakTag("settings.sandbox.riskyMode")
            Text(model.riskyMode.detail).font(.callout).foregroundStyle(.secondary)
            if model.riskyRules.isEmpty {
                Text("Nothing remembered yet.").foregroundStyle(.secondary)
            } else {
                ForEach(model.riskyRules) { rule in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: "\(rule.agentName): \(rule.token)").font(.callout.monospaced())
                            Text(verbatim: rule.reason).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Remove") { model.removeRiskyRule(rule.id) }
                            .controlSize(.small)
                    }
                }
            }
        } header: {
            // UI pass 5 Dec: modifiers go on the header (on the Section, its header drew centred).
            Group {
                Text("Risky commands")
            }
            .tweakTag("settings.sandbox.risky")
        } footer: {
            Text(
                "Risky: reaching for the network, root, credentials or system files from the sandbox. The sandbox stays offline either way; this decides whether such a try runs at all. Three refusals in one run stop the task."
            )
        }
    }
}
