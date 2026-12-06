import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Synchronization
import Testing

// p8-schedules (RT-020): when a schedule is due, its template becomes a task through the queue;
// missed times are never caught up.
private var utc: Calendar {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c
}

private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

@Suite struct ScheduleTests {
    @Test func cadencesFindTheirNextTime() {
        let now = date("2026-11-22T10:30:00Z")  // a Sunday
        #expect(
            Cadence.once(date("2026-11-23T09:00:00Z")).next(after: now, calendar: utc)
                == date("2026-11-23T09:00:00Z")
        )
        #expect(Cadence.once(date("2026-11-21T09:00:00Z")).next(after: now, calendar: utc) == nil)
        #expect(
            Cadence.daily(hour: 9, minute: 0).next(after: now, calendar: utc) == date("2026-11-23T09:00:00Z")
        )
        #expect(
            Cadence.daily(hour: 11, minute: 15).next(after: now, calendar: utc)
                == date("2026-11-22T11:15:00Z")
        )
        // Monday and Friday (Calendar weekdays: Sunday = 1).
        #expect(
            Cadence.weekly(weekdays: [2, 6], hour: 8, minute: 0).next(after: now, calendar: utc)
                == date("2026-11-23T08:00:00Z")
        )
        #expect(Cadence.everyHours(6).next(after: now, calendar: utc) == date("2026-11-22T16:30:00Z"))
    }

    @Test func cadencesAreValidated() {
        #expect(Cadence.daily(hour: 24, minute: 0).problem != nil)
        #expect(Cadence.weekly(weekdays: [], hour: 8, minute: 0).problem != nil)
        #expect(Cadence.everyHours(0).problem != nil)
        #expect(Cadence.everyHours(6).problem == nil)
    }

    final class Rig: Sendable {
        let stores: EngineStores
        let agent: AgentProfile
        let template: TaskTemplate
        let submitted = Mutex<[NewTask]>([])

        init(stores: EngineStores, agent: AgentProfile, template: TaskTemplate) {
            self.stores = stores
            self.agent = agent
            self.template = template
        }

        static func make() async throws -> Rig {
            let stores = try MinionsStores.inMemory()
            let agent = AgentProfile(name: "Scout", instructions: "x", allowedCapabilities: [.workspaceRead])
            try await stores.agents.saveAgent(agent)
            let template = TaskTemplate(
                name: "Daily summary",
                agentID: agent.id,
                request: "Summarise",
                grants: [],
                taskType: .writing
            )
            try await stores.templates.save(template)
            return Rig(stores: stores, agent: agent, template: template)
        }

        func scheduler(_ now: Date, fail: Bool = false) -> Scheduler {
            let stores = stores
            return Scheduler(
                stores: stores,
                calendar: utc,
                now: { now },
                submit: { [self] new in
                    if fail { throw MinionsError.capabilityNotGranted(.webSearch) }
                    submitted.withLock { $0.append(new) }
                    return try await stores.lifecycle.create(new, by: .system)
                }
            )
        }
    }

    @Test func aDueScheduleStartsItsTemplateOnceAndMovesOn() async throws {
        let rig = try await Rig.make()
        let saved = try await rig.stores.schedules.save(
            Schedule(name: "Morning", templateID: rig.template.id, cadence: .daily(hour: 9, minute: 0)),
            now: date("2026-11-22T08:00:00Z"),
            calendar: utc
        )
        #expect(saved.nextRun == date("2026-11-22T09:00:00Z"))
        // Not yet due.
        #expect(try await rig.scheduler(date("2026-11-22T08:59:00Z")).tick().isEmpty)
        let ran = try await rig.scheduler(date("2026-11-22T09:00:20Z")).tick()
        #expect(ran.count == 1)
        #expect(rig.submitted.withLock { $0.first?.request } == "Summarise")
        #expect(rig.submitted.withLock { $0.first?.taskType } == .writing)
        let after = try #require(try await rig.stores.schedules.schedules().first)
        #expect(after.nextRun == date("2026-11-23T09:00:00Z"))
        #expect(after.lastRun == date("2026-11-22T09:00:20Z"))
        #expect(after.lastOutcome == "Started a task.")
        // A second tick at the same time does nothing.
        #expect(try await rig.scheduler(date("2026-11-22T09:00:40Z")).tick().isEmpty)
    }

    @Test func missedTimesAreSkippedNotCaughtUp() async throws {
        let rig = try await Rig.make()
        _ = try await rig.stores.schedules.save(
            Schedule(name: "Hourly", templateID: rig.template.id, cadence: .everyHours(1)),
            now: date("2026-11-22T08:00:00Z"),
            calendar: utc
        )
        // The app was closed for five hours: one run now? No — the time passed long ago.
        let ran = try await rig.scheduler(date("2026-11-22T13:30:00Z")).tick()
        #expect(ran.isEmpty)
        #expect(rig.submitted.withLock { $0 }.isEmpty)
        let after = try #require(try await rig.stores.schedules.schedules().first)
        #expect(after.nextRun == date("2026-11-22T14:30:00Z"))
        #expect(after.lastOutcome?.hasPrefix("Missed") == true)
    }

    @Test func aRefusedRunIsRecordedAndAMissingTemplatePausesTheSchedule() async throws {
        let rig = try await Rig.make()
        _ = try await rig.stores.schedules.save(
            Schedule(name: "Morning", templateID: rig.template.id, cadence: .daily(hour: 9, minute: 0)),
            now: date("2026-11-22T08:00:00Z"),
            calendar: utc
        )
        _ = try await rig.scheduler(date("2026-11-22T09:00:05Z"), fail: true).tick()
        let refused = try #require(try await rig.stores.schedules.schedules().first)
        #expect(refused.lastOutcome?.hasPrefix("Not started:") == true)
        #expect(refused.nextRun == date("2026-11-23T09:00:00Z"))

        try await rig.stores.templates.delete(id: rig.template.id)
        _ = try await rig.scheduler(date("2026-11-23T09:00:05Z")).tick()
        let paused = try #require(try await rig.stores.schedules.schedules().first)
        #expect(!paused.enabled)
        #expect(paused.lastOutcome == "Paused: its template was deleted.")
    }

    @Test func aOnceScheduleFinishesAfterItsRun() async throws {
        let rig = try await Rig.make()
        _ = try await rig.stores.schedules.save(
            Schedule(name: "Once", templateID: rig.template.id, cadence: .once(date("2026-11-22T09:00:00Z"))),
            now: date("2026-11-22T08:00:00Z"),
            calendar: utc
        )
        _ = try await rig.scheduler(date("2026-11-22T09:00:10Z")).tick()
        let done = try #require(try await rig.stores.schedules.schedules().first)
        #expect(done.nextRun == nil && !done.enabled)
    }
}
