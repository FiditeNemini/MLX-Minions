import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Synchronization
import Testing

// UAT 30 Nov: a running turn's reasoning and text reach an open thread while the model writes
// them. In memory only (never the store, status events or audit); the stored step is written
// once at the end of the turn, as before; the live view clears when the turn ends.
@Suite struct LiveTurnsTests {
    @Test func piecesAccumulateAndSubscribersSeeThemUntilTheTurnEnds() async throws {
        let live = LiveTurns(interval: .zero)
        let task = UUID()
        let updates = await live.updates(for: task)
        await live.append(task, reasoning: "Think")
        await live.append(task, reasoning: "ing.")
        await live.append(task, text: "Answer")
        await live.end(task)
        var seen: [LiveTurn?] = []
        for await update in updates {
            seen.append(update)
            if update == nil { break }
        }
        #expect(seen.compactMap { $0 }.last == LiveTurn(reasoning: "Thinking.", text: "Answer"))
        #expect(seen.last == .some(nil))
        #expect(await live.current(task) == nil)
    }

    @Test func updatesAreThrottledButTheLatestIsKept() async throws {
        let live = LiveTurns(interval: .seconds(10))
        let task = UUID()
        for piece in ["a", "b", "c"] { await live.append(task, text: piece) }
        // Nothing was sent after the first piece within the interval, but the state is current.
        #expect(await live.current(task) == LiveTurn(reasoning: "", text: "abc"))
        #expect(await live.broadcasts(task) == 1)
    }

    @Test func theLoopStreamsATurnAndClearsIt() async throws {
        let stores = try MinionsStores.inMemory()
        let agent = AgentProfile(name: "Scout", instructions: "Be brief.")
        try await stores.agents.saveAgent(agent)
        let task = try await stores.lifecycle.create(NewTask(agentID: agent.id, request: "2+2?"), by: .user)
        let live = LiveTurns(interval: .zero)
        let updates = await live.updates(for: task.id)
        let model = LoopScriptModel([
            .events([.reasoning("Add "), .reasoning("them."), .text("4"), finished()])
        ])
        var options = AgentLoopOptions()
        options.live = live
        let done = try await AgentLoop(
            stores: stores,
            model: model,
            tools: ToolRegistry([]),
            options: options
        )
        .run(taskID: task.id)
        #expect(done.finalAnswer == "4")
        var seen: [LiveTurn?] = []
        for await update in updates {
            seen.append(update)
            if update == nil { break }
        }
        #expect(seen.compactMap { $0 }.last == LiveTurn(reasoning: "Add them.", text: "4"))
        #expect(await live.current(task.id) == nil)
    }
}
