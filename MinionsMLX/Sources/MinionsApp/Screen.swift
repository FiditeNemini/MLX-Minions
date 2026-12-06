import MinionsPresentation
import SwiftUI

/// Sidebar pages. Each maps to a Minions page (the behavioural spec).
enum Screen: String, CaseIterable, Identifiable, Hashable, SidebarScreen {
    static let sections = ["Work", "Automation", "System"]

    case dashboard, agents, tasks, artifacts, messages, observer
    case schedules, templates, skills, toolsets, benchmarks, tuning
    case audit, backup, setup, help

    var id: String { rawValue }

    var title: String {
        switch self {
        case .help: "Help & Feedback"
        default: rawValue.capitalized
        }
    }

    var symbol: String {
        switch self {
        case .dashboard: "square.grid.2x2"
        case .agents: "person.2"
        case .tasks: "list.bullet.rectangle"
        case .artifacts: "doc.on.doc"
        case .messages: "bubble.left.and.bubble.right"
        case .observer: "point.3.connected.trianglepath.dotted"
        case .schedules: "calendar.badge.clock"
        case .templates: "square.on.square"
        case .skills: "wand.and.stars"
        case .toolsets: "shippingbox"
        case .benchmarks: "speedometer"
        case .tuning: "slider.horizontal.3"
        case .audit: "checkmark.shield"
        case .backup: "externaldrive"
        case .setup: "checklist"
        case .help: "questionmark.circle"
        }
    }

    var section: String {
        switch self {
        case .dashboard, .agents, .tasks, .artifacts, .messages, .observer: "Work"
        case .schedules, .templates, .skills, .toolsets, .benchmarks, .tuning: "Automation"
        case .audit, .backup, .setup, .help: "System"
        }
    }
}
