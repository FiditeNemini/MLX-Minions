import AppKit
import Foundation
import MinionsCore
import MinionsPresentation
import UserNotifications

/// p8-notifications (OB-005): a macOS notification when a task needs your answer, finishes or
/// fails, only while MLX-Minions isn't the front app. Clicking one opens the task.
extension AppModel {
    static let notificationsKey = "notifications.enabled"

    var notificationsOn: Bool {
        UserDefaults.standard.object(forKey: Self.notificationsKey) as? Bool ?? true
    }

    func setNotifications(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.notificationsKey)
        notificationsRevision += 1
        if on { Task { await requestNotificationPermission() } }
    }

    /// Asks macOS once; later calls return the stored answer.
    func requestNotificationPermission() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    /// Called for each status event after the task is read again.
    func notifyIfNeeded(_ event: StatusEvent, _ task: TaskRecord) {
        guard notificationsOn, !NSApp.isActive else { return }
        let agent = task.agentSnapshot?.name ?? agents.first { $0.id == task.agentID }?.name ?? "An agent"
        guard let notice = TaskNotice.make(event, task: task, agent: agent) else { return }
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.sound = .default
        content.userInfo = ["task": notice.taskID.uuidString]
        let request = UNNotificationRequest(
            identifier: "task-\(notice.taskID.uuidString)-\(event.sequence)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }
}

/// Opens the task a clicked notification is about.
final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    weak var model: AppModel?

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard let text = response.notification.request.content.userInfo["task"] as? String,
            let id = UUID(uuidString: text)
        else { return }
        await MainActor.run {
            model?.openTask(id)
            NSApp.activate()
        }
    }
}
