import ArgumentParser
import Foundation
import MinionsCore
import MinionsEngine
import MinionsPresentation
import MinionsStore
import MinionsWeb

/// p7-observer (D-052): the observer for a data folder, from the command line, until Ctrl-C.
struct ObserveCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "observe",
        abstract: "Serve the read-only observer board for a data folder on 127.0.0.1 until stopped."
    )

    @Option(help: "The data folder to watch (not the app's own while it is open).")
    var data: String

    @Flag(help: "Also let other devices on this network open it (D-057; plain HTTP).")
    var lan = false

    @Option(help: "Port (default: any free one).")
    var port: UInt16?

    @Flag(help: "Show agents as letters, not their names (D-061).")
    var hideNames = false

    @Flag(
        help:
            "Play a scripted multi-agent run into the data folder, over and over (p7-map). Use a throwaway folder: it adds demo tasks' status events."
    )
    var demo = false

    func run() async throws {
        let stores = try TaskConsole.stores(in: data)
        let server = ObserverServer(status: stores.status, recordings: stores.recordings)
        server.setThemes(ThemeCatalog.load(userFolder: nil).observerThemes, preselected: "standard")
        let bound = try await server.start(preferredPort: port, lan: lan)
        if !hideNames {
            let agents = try await stores.agents.agents()
            await server.setAgentNames(
                Dictionary(agents.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
            )
        }
        print("observer: http://127.0.0.1:\(bound)/  viewer code: \(server.access.code)")
        for url in server.lanURLs { print("on your network: \(url.absoluteString)") }
        fflush(stdout)
        guard demo else {
            while !Task.isCancelled { try await Task.sleep(for: .seconds(3600)) }
            return
        }
        print("demo: playing a scripted run every ~40 s into \(data)")
        fflush(stdout)
        let agents = ObserverDemo.Agents()
        if !hideNames {
            await server.setAgentNames([
                agents.lead: "Orchestrator", agents.coder: "Coder", agents.tester: "Tester",
            ])
        }
        let recording = UUID()
        while !Task.isCancelled {
            let began = Date()
            for step in ObserverDemo.run(agents: agents) {
                try await Task.sleep(for: .seconds(step.delay))
                var event = step.event
                event.timestamp = Date()
                _ = try await stores.status.enqueue(event)
            }
            // The run just played, shared for replay (one recording, replaced each time).
            try await stores.recordings.save(
                ObserverRecording(id: recording, name: "Last demo run", from: began, to: Date())
            )
            try await server.reloadRecordings()
            try await Task.sleep(for: .seconds(8))
        }
    }
}
