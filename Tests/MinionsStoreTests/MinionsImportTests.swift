import Foundation
import GRDB
import MinionsCore
import MinionsEngine
import MinionsStore
import Testing

// p9-import (OP-010, D-051).

private func json(_ text: String) -> Data { Data(text.utf8) }

private let source = MinionsSource(
    agents: [
        json(
            #"{"id":"agent-atlas","name":"Atlas","description":"Planner.","instructions":"Plan first.","endpoint":"","model":"","enabled":true}"#
        ),
        json(
            #"{"id":"agent-scout","name":"Scout","description":"","instructions":"Cite sources.","endpoint":"","model":"x.gguf","enabled":false}"#
        ),
        json(#"{"broken": true}"#),
    ],
    templates: [
        json(
            #"{"id":"t1","name":"Weekly report","prompt":"Summarise the week.","agentId":"agent-atlas","project":null,"type":"writing","readWorkspace":true,"sandboxed":false,"webAccess":true,"delegate":false,"onion":true,"createdAt":1,"updatedAt":1}"#
        ),
        json(
            #"{"id":"t2","name":"Anyone","prompt":"x","agentId":null,"project":null,"type":"general","readWorkspace":false,"sandboxed":false,"webAccess":false,"delegate":false,"onion":false,"createdAt":1,"updatedAt":1}"#
        ),
    ],
    schedules: [
        json(
            #"{"id":"s1","name":"Monday news","prompt":"News.","agentId":"agent-scout","project":null,"type":"research","readWorkspace":false,"sandboxed":true,"webAccess":false,"delegate":true,"onion":false,"repeat":{"kind":"weekly","days":[0,6]},"time":"09:30","enabled":true,"nextRun":null,"lastRun":null,"lastTask":null,"note":null,"createdAt":1}"#
        ),
        json(
            #"{"id":"s2","name":"Bad time","prompt":"x","agentId":"agent-scout","project":null,"type":"general","readWorkspace":false,"sandboxed":false,"webAccess":false,"delegate":false,"onion":false,"repeat":{"kind":"daily"},"time":"25:00","enabled":true,"nextRun":null,"lastRun":null,"lastTask":null,"note":null,"createdAt":1}"#
        ),
    ],
    tasks: [
        json(
            #"{"id":"task-1","title":"Plan","prompt":"Plan it.","status":"completed","agent":"agent-atlas","output":"Done.","error":null,"createdAt":1700000000000,"updatedAt":1700000060000,"type":"general","events":[]}"#
        ),
        json(
            #"{"id":"task-2","title":"","prompt":"Broken run","status":"failed","agent":"agent-gone","output":"","error":"boom","createdAt":1700000100000,"updatedAt":1700000100000,"events":[]}"#
        ),
        json(
            #"{"id":"task-3","title":"Still going","prompt":"x","status":"running","agent":null,"output":"","error":null,"createdAt":1700000200000,"updatedAt":1700000200000,"events":[]}"#
        ),
    ]
)

@Suite struct MinionsImportTests {
    @Test func importsAgentsTemplatesPausedSchedulesAndFinishedHistory() async throws {
        let stores = try MinionsStores.inMemory()
        try await stores.agents.saveAgent(
            AgentProfile(name: "scout", instructions: "Mine.", allowedCapabilities: [.sandbox])
        )
        let report = try await MinionsImport.run(source, into: stores)
        #expect(report.agents == 1 && report.templates == 1 && report.schedules == 1 && report.tasks == 2)

        let agents = try await stores.agents.agents()
        let atlas = try #require(agents.first { $0.name == "Atlas" })
        #expect(atlas.instructions == "Planner.\n\nPlan first.")
        #expect(atlas.allowedCapabilities.isEmpty)  // nothing until the user says so
        #expect(agents.first { $0.name == "scout" }?.instructions == "Mine.")  // the existing one stays

        let templates = try await stores.templates.templates()
        let weekly = try #require(templates.first { $0.name == "Weekly report" })
        #expect(weekly.agentID == atlas.id)
        #expect(weekly.grants == [.workspaceRead, .webSearch, .webFetch, .webOnion])  // D-056
        #expect(weekly.taskType == .writing)

        let schedule = try #require(try await stores.schedules.schedules().first)
        #expect(schedule.name == "Monday news" && !schedule.enabled)
        #expect(schedule.cadence == .weekly(weekdays: [2, 1], hour: 9, minute: 30))  // Mon, Sun
        let behind = try #require(templates.first { $0.id == schedule.templateID })
        #expect(behind.grants == [.sandbox, .delegation])

        let history = try await stores.history.importedTasks()
        #expect(history.map(\.id) == ["task-2", "task-1"])
        #expect(history[1].agentName == "Atlas" && history[1].output == "Done.")
        #expect(history[0].title == "Broken run" && history[0].error == "boom")

        let notes = report.notes.joined(separator: "\n")
        #expect(notes.contains("1 agents couldn't be read"))
        #expect(notes.contains("Anyone has no agent"))
        #expect(!notes.contains("onion"))  // D-056: carried over now
        #expect(notes.contains("Bad time"))
        #expect(notes.contains("1 unfinished task was left out"))
    }

    @Test func runningItAgainAddsNothing() async throws {
        let stores = try MinionsStores.inMemory()
        _ = try await MinionsImport.run(source, into: stores)
        let again = try await MinionsImport.run(source, into: stores)
        #expect(again.agents == 0 && again.templates == 0 && again.schedules == 0 && again.tasks == 0)
        #expect(try await stores.templates.templates().count == 2)  // the template and the schedule's
        #expect(try await stores.history.importedTasks().count == 2)
    }

    @Test func onceSchedulesUseLocalTime() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London")!
        let stores = try MinionsStores.inMemory()
        let one = MinionsSource(
            agents: [json(#"{"id":"a","name":"A","description":"","instructions":"x"}"#)],
            schedules: [
                json(
                    #"{"name":"Once","prompt":"p","agentId":"a","type":"general","readWorkspace":false,"sandboxed":false,"webAccess":false,"delegate":false,"onion":false,"repeat":{"kind":"once","date":"2027-01-05"},"time":"08:15"}"#
                )
            ]
        )
        _ = try await MinionsImport.run(one, into: stores, calendar: calendar)
        let schedule = try #require(try await stores.schedules.schedules().first)
        let expected = calendar.date(from: DateComponents(year: 2027, month: 1, day: 5, hour: 8, minute: 15))!
        #expect(schedule.cadence == .once(expected))
    }
}

@Suite struct MinionsSourceReaderTests {
    private func makeMinions(version: Int) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "minions-src-\(UUID().uuidString)"
        )
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let queue = try DatabaseQueue(path: folder.appendingPathComponent(MinionsSourceReader.fileName).path)
        try queue.write { db in
            try db.execute(sql: "PRAGMA journal_mode=WAL")
            try db.execute(sql: "CREATE TABLE agents (id TEXT PRIMARY KEY, body TEXT NOT NULL)")
            try db.execute(
                sql:
                    "CREATE TABLE tasks (id TEXT PRIMARY KEY, created_at INTEGER NOT NULL, body TEXT NOT NULL)"
            )
            try db.execute(sql: "INSERT INTO agents VALUES ('a', ?)", arguments: [#"{"id":"a","name":"A"}"#])
            try db.execute(sql: "PRAGMA user_version = \(version)")
        }
        try queue.close()
        return folder
    }

    @Test func readsACopyAndLeavesTheOriginalAlone() throws {
        let folder = try makeMinions(version: 3)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(MinionsSourceReader.fileName)
        let before = try Data(contentsOf: file)
        let modified = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        let source = try MinionsSourceReader.read(folder: folder)
        #expect(source.agents.count == 1 && source.tasks.isEmpty && source.templates.isEmpty)
        #expect(try Data(contentsOf: file) == before)
        #expect(
            try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
                == modified
        )
    }

    @Test func refusesNewerOrMissingData() throws {
        let folder = try makeMinions(version: 4)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(throws: MinionsSourceReader.ReadError.newerVersion(4)) {
            try MinionsSourceReader.read(folder: folder)
        }
        #expect(throws: MinionsSourceReader.ReadError.notFound) {
            try MinionsSourceReader.read(folder: folder.appendingPathComponent("nope"))
        }
    }
}

@Suite struct ObserverRecordingStoreTests {
    @Test func atMostFiveRecordingsAreKept() async throws {
        let stores = try MinionsStores.inMemory()
        var saved: [ObserverRecording] = []
        for n in 0..<5 {
            let r = ObserverRecording(
                name: "R\(n)",
                from: Date(timeIntervalSince1970: Double(n)),
                to: .distantFuture
            )
            try await stores.recordings.save(r)
            saved.append(r)
        }
        await #expect(throws: TaskStoreError.self) {
            try await stores.recordings.save(
                ObserverRecording(name: "Sixth", from: .distantPast, to: .distantFuture)
            )
        }
        var renamed = saved[0]
        renamed.name = "Renamed"
        try await stores.recordings.save(renamed)  // replacing one is fine
        try await stores.recordings.delete(id: saved[1].id)
        let names = try await stores.recordings.recordings().map(\.name)
        #expect(names.count == 4 && names.contains("Renamed"))
    }
}
