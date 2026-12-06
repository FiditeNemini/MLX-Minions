import AppKit
import Foundation
import MinionsCore
import MinionsEngine
import UserNotifications

/// Safety monitor (D-065): Pause All Agents and the high-risk flag notifications. The window
/// itself is `SafetyMonitorWindow`; this is the part that runs whether or not it is open.
extension AppModel {
    /// A status event as the monitor map draws it (monitor-map, D-066).
    struct RecordedPulse: Identifiable, Equatable {
        let id = UUID()
        let event: StatusEvent
        let at: Date
    }

    /// Keeps the map's recent events: the newest 60, none older than five seconds.
    func recordPulse(_ event: StatusEvent) {
        let now = Date()
        mapPulses.removeAll { now.timeIntervalSince($0.at) > 5 }
        mapPulses.append(RecordedPulse(event: event, at: now))
        if mapPulses.count > 60 { mapPulses.removeFirst(mapPulses.count - 60) }
    }

    var monitor: SafetyMonitor { SafetyMonitor(stores: engine.stores) }

    /// Pauses every agent, or resumes them. Audited by the queue.
    func setAgentsPaused(_ paused: Bool) {
        Task {
            do {
                if paused {
                    try await queue.pauseAll(by: .user)
                } else {
                    try await queue.resumeAll(by: .user)
                }
            } catch {
                report(error, doing: paused ? "pause all agents" : "resume the agents")
            }
            agentsPaused = await queue.isPaused
        }
    }

    /// Called for each status event: reads the task's timeline and posts a notification for each
    /// high flag on an entry made since launch that hasn't been announced yet (user, 25 Nov: high
    /// flags notify; low ones show in the monitor only).
    func checkRiskFlags(taskID: UUID) async {
        guard let timeline = try? await monitor.timeline(taskID: taskID) else { return }
        flaggedTasks[taskID] = timeline.severity
        scannedFlags.insert(taskID)
        for entry in timeline.entries where entry.at >= launchedAt {
            for flag in entry.flags where flag.severity == .high {
                let key = "\(taskID.uuidString)/\(entry.id)/\(flag.kind.rawValue)"
                guard announcedFlags.insert(key).inserted else { continue }
                notifyRisk(flag, task: timeline.task, key: key)
            }
        }
    }

    /// Reads the highest flag of tasks not yet looked at (the monitor's sidebar), oldest last.
    func scanRiskFlags(_ ids: [UUID]) async {
        for id in ids where !scannedFlags.contains(id) {
            guard !Task.isCancelled else { return }
            scannedFlags.insert(id)
            if let timeline = try? await monitor.timeline(taskID: id) { flaggedTasks[id] = timeline.severity }
        }
    }

    private func notifyRisk(_ flag: RiskFlag, task: TaskRecord, key: String) {
        guard notificationsOn else { return }
        let agent = task.agentSnapshot?.name ?? agents.first { $0.id == task.agentID }?.name ?? "An agent"
        let content = UNMutableNotificationContent()
        content.title = "\(flag.kind.title): \(agent)"
        // The reason is built from fixed text and bounded values; still one line, capped.
        content.body = String(flag.reason.prefix(200))
        content.sound = .default
        content.userInfo = ["task": task.id.uuidString, "monitor": true]
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "risk-\(key)", content: content, trigger: nil)
        )
    }
}
