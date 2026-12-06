import MinionsCore
import MinionsEngine
import MinionsPresentation
import SwiftUI

/// p8-schedules (RT-020).
extension AppModel {
    /// Every 30 s for the life of the window: starts due schedules through the queue.
    func runSchedules() async {
        let queue = queue
        let gate = queue.pauseGate
        let scheduler = Scheduler(
            stores: engine.stores,
            held: { gate.isPaused },
            submit: { new in try await queue.submit(new, by: .system) }
        )
        while !Task.isCancelled {
            do {
                if try await !scheduler.tick().isEmpty { schedulesRevision += 1 }
            } catch is CancellationError {
                return
            } catch {
                report(error, doing: "run a schedule")
            }
            try? await Task.sleep(for: .seconds(30))
            schedulesRevision += 1
        }
    }

    func schedules() async -> [Schedule] { (try? await engine.stores.schedules.schedules()) ?? [] }

    /// Returns nil when saved, else why not.
    func saveSchedule(_ schedule: Schedule) async -> String? {
        do {
            _ = try await engine.stores.schedules.save(schedule, now: Date(), calendar: .current)
            try await engine.stores.audit.append(
                AuditDraft(
                    actor: .user,
                    action: .scheduleSaved,
                    detail: try AuditDetail(["schedule": .string(schedule.id.uuidString)])
                )
            )
            schedulesRevision += 1
            return nil
        } catch {
            return AppModel.message(error)
        }
    }

    func deleteSchedule(_ id: UUID) async {
        do {
            try await engine.stores.schedules.delete(id: id)
            try await engine.stores.audit.append(
                AuditDraft(
                    actor: .user,
                    action: .scheduleDeleted,
                    detail: try AuditDetail(["schedule": .string(id.uuidString)])
                )
            )
            schedulesRevision += 1
        } catch {
            report(error, doing: "delete the schedule")
        }
    }
}

struct SchedulesScreen: View {
    @Environment(AppModel.self) private var model
    @State private var schedules: [Schedule] = []
    @State private var templates: [TaskTemplate] = []
    @State private var selection: UUID?
    @State private var edited: Schedule?
    @State private var problem: String?
    @State private var loaded = false

    var body: some View {
        ResizableSplit(key: "schedules.listWidth", defaultWidth: 280, range: 260...560) {
            VStack(spacing: 0) {
                List(schedules, selection: $selection) { schedule in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(schedule.name).lineLimit(1)
                        Text(
                            schedule.enabled
                                ? "Next: \(schedule.nextRun?.formatted(date: .abbreviated, time: .shortened) ?? "–")"
                                : "Off"
                        )
                        .font(.caption)
                        .foregroundStyle(schedule.enabled ? Color.secondary : Color.orange)
                    }
                    .frame(height: 36)
                    .tag(schedule.id)
                }
                .overlay {
                    if loaded && schedules.isEmpty {
                        ContentUnavailableView(
                            "No Schedules",
                            systemImage: "calendar.badge.clock",
                            description: Text(
                                templates.isEmpty
                                    ? "A schedule starts a task from a template. Save a task as a template first."
                                    : "Add one to start a task from a template at set times."
                            )
                        )
                    }
                }
                // A row inserted while the list is on screen kept a stale layout (its second line
                // missing): rebuild the rows whenever the set of schedules changes.
                .id(schedules.map(\.id))
                .accessibilityIdentifier("schedules.list")
                ActionBar {
                    Button("New Schedule", systemImage: "plus") {
                        guard let template = templates.first else { return }
                        selection = nil
                        edited = Schedule(
                            name: template.name,
                            templateID: template.id,
                            cadence: .daily(hour: 9, minute: 0)
                        )
                    }
                    .disabled(templates.isEmpty)
                    .accessibilityIdentifier("schedules.new")
                    Spacer()
                }
            }
            .tweakTag("schedules.list")
        } trailing: {

            Group {
                if let edited {
                    // The editor keeps its own copy: binding into the optional crashed when it
                    // became nil during a save or delete.
                    ScheduleEditor(
                        initial: edited,
                        templates: templates,
                        problem: problem,
                        isNew: !schedules.contains { $0.id == edited.id },
                        save: { value in
                            problem = await model.saveSchedule(value)
                            if problem == nil {
                                await reload()
                                self.edited = schedules.first { $0.id == value.id } ?? value
                                selection = value.id
                            }
                        },
                        delete: { id in
                            selection = nil
                            self.edited = nil
                            await model.deleteSchedule(id)
                            await reload()
                        }
                    )
                    .id(edited.id)
                } else {
                    ContentUnavailableView("Select a Schedule", systemImage: "calendar.badge.clock")
                }
            }
            .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: selection) {
            if let selection, let found = schedules.first(where: { $0.id == selection }),
                found.id != edited?.id
            {
                edited = found
            }
            problem = nil
        }
        .task(id: model.schedulesRevision) {
            if model.agents.isEmpty { await model.loadAgents() }
            await reload()
        }
        .tweakTag("schedules.page")
    }

    private func reload() async {
        schedules = await model.schedules()
        templates = await model.templates()
        loaded = true

    }
}

private struct ScheduleEditor: View {
    @State private var schedule: Schedule
    /// UI pass 5 Dec: Delete… asks first, like every other editor.
    @State private var confirmDelete = false
    let templates: [TaskTemplate]
    let problem: String?
    let isNew: Bool
    let save: (Schedule) async -> Void
    let delete: (UUID) async -> Void

    init(
        initial: Schedule,
        templates: [TaskTemplate],
        problem: String?,
        isNew: Bool,
        save: @escaping (Schedule) async -> Void,
        delete: @escaping (UUID) async -> Void
    ) {
        _schedule = State(initialValue: initial)
        self.templates = templates
        self.problem = problem
        self.isNew = isNew
        self.save = save
        self.delete = delete
    }

    enum Kind: String, CaseIterable {
        case once = "Once"
        case daily = "Daily"
        case weekly = "Weekly"
        case hours = "Every N Hours"
    }

    var body: some View {
        Form {
            TextField("Name", text: $schedule.name).accessibilityIdentifier("schedules.name")
            Picker("Template", selection: $schedule.templateID) {
                ForEach(templates) { Text($0.name).tag($0.id) }
            }
            Toggle("On", isOn: $schedule.enabled).accessibilityIdentifier("schedules.enabled")
            Section("When") {
                Picker("Repeat", selection: kind) {
                    ForEach(Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("schedules.kind")
                switch schedule.cadence {
                case .once(let at):
                    DatePicker("At", selection: Binding(get: { at }, set: { schedule.cadence = .once($0) }))
                case .daily:
                    DatePicker("At", selection: time, displayedComponents: .hourAndMinute)
                case .weekly(let days, _, _):
                    HStack {
                        ForEach(1...7, id: \.self) { day in
                            let on = days.contains(day)
                            Button {
                                if case .weekly(var d, let h, let m) = schedule.cadence {
                                    if on { d.remove(day) } else { d.insert(day) }
                                    schedule.cadence = .weekly(weekdays: d, hour: h, minute: m)
                                }
                            } label: {
                                Text(Calendar.current.veryShortWeekdaySymbols[day - 1])
                                    .font(.callout.weight(on ? .semibold : .regular))
                                    .frame(width: 26, height: 22)
                                    .foregroundStyle(on ? Color.white : Color.primary)
                                    .background(
                                        RoundedRectangle(cornerRadius: 5)
                                            .fill(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
                                    )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Calendar.current.weekdaySymbols[day - 1])
                            .accessibilityAddTraits(on ? .isSelected : [])
                        }
                    }
                    DatePicker("At", selection: time, displayedComponents: .hourAndMinute)
                case .everyHours(let n):
                    Stepper(
                        "Every \(n) hour\(n == 1 ? "" : "s")",
                        value: Binding(get: { n }, set: { schedule.cadence = .everyHours($0) }),
                        in: 1...168
                    )
                }
                Text(schedule.cadence.summary).font(.caption).foregroundStyle(.secondary)
            }
            if !isNew {
                Section("Last run") {
                    LabeledContent(
                        "When",
                        value: schedule.lastRun?.formatted(date: .abbreviated, time: .shortened) ?? "Not yet"
                    )
                    if let outcome = schedule.lastOutcome { Text(outcome).font(.callout) }
                }
            }
            Text(
                "The task starts as if you had started it from the template: the agent's grants and Settings ▸ Web still apply. If MLX-Minions isn't running at that time, the run is skipped, not made up later."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .formStyle(.grouped)
        .formColumn()
        // UAT 2 Dec: pinned under the form, so Save stays on a 14-inch screen.
        .pinnedActions {
            if !isNew {
                Button("Delete…", role: .destructive) { confirmDelete = true }
                    .accessibilityIdentifier("schedules.delete")
            }
            if let problem { Text(problem).foregroundStyle(.red).font(.caption).lineLimit(2) }
            Spacer()
            Button("Save") { Task { await save(schedule) } }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("schedules.save")
        }
        .confirmationDialog("Delete \u{201C}\(schedule.name)\u{201D}?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { Task { await delete(schedule.id) } }
        } message: {
            Text("The schedule stops. Its template and the tasks it started are kept.")
        }
    }

    private var kind: Binding<Kind> {
        Binding {
            switch schedule.cadence {
            case .once: .once
            case .daily: .daily
            case .weekly: .weekly
            case .everyHours: .hours
            }
        } set: { new in
            let (h, m) = hourMinute
            switch new {
            case .once: schedule.cadence = .once(Date().addingTimeInterval(3600))
            case .daily: schedule.cadence = .daily(hour: h, minute: m)
            case .weekly: schedule.cadence = .weekly(weekdays: [2, 3, 4, 5, 6], hour: h, minute: m)
            case .hours: schedule.cadence = .everyHours(6)
            }
        }
    }

    private var hourMinute: (Int, Int) {
        switch schedule.cadence {
        case .daily(let h, let m), .weekly(_, let h, let m): (h, m)
        default: (9, 0)
        }
    }

    private var time: Binding<Date> {
        Binding {
            let (h, m) = hourMinute
            return Calendar.current.date(bySettingHour: h, minute: m, second: 0, of: Date()) ?? Date()
        } set: { date in
            let c = Calendar.current.dateComponents([.hour, .minute], from: date)
            switch schedule.cadence {
            case .daily: schedule.cadence = .daily(hour: c.hour ?? 9, minute: c.minute ?? 0)
            case .weekly(let days, _, _):
                schedule.cadence = .weekly(weekdays: days, hour: c.hour ?? 9, minute: c.minute ?? 0)
            default: break
            }
        }
    }
}
