import Foundation
import MinionsTelemetry

// tel-instrument (debug-telemetry spec §7.3, D-118): the engine's debug-telemetry events. Every
// call goes through `DebugTelemetry.record`, whose event is an autoclosure: in a normal build
// nothing here builds an event, reads content or allocates. In a telemetry build (team debugging
// only) the records carry content, tool arguments and results, and the model's thinking; they stay
// on the Mac until the user makes a bundle, which is scanned and redacted first (spec §6).

/// The categories the engine writes to (`TelemetryCategory` raw names; spec §4).
enum TelemetryArea: String {
    case scheduler, runs, tools, model, transcripts, benchmarks, sandbox, web, messaging
}

enum EngineTelemetry {
    typealias Field = TelemetryEvent.Field

    /// Text fields are cut to this many UTF-8 bytes (transcripts and tool results get more).
    static let textLimit = 4_096
    static let contentLimit = 64 * 1024

    @inline(__always)
    static func record(
        _ area: TelemetryArea,
        _ name: String,
        task: UUID? = nil,
        run: UUID? = nil,
        agent: UUID? = nil,
        fields: @autoclosure () -> [String: Field] = [:]
    ) {
        DebugTelemetry.record(
            TelemetryEvent(
                area.rawValue,
                name,
                task: task,
                run: run,
                agent: agent,
                corr: task.map(correlation),
                fields: fields()
            )
        )
    }

    /// Follows one task through scheduler → run → tool → model (spec §4 `corr`): its subtasks
    /// carry their own, and their parent is a field.
    static func correlation(_ task: UUID) -> String {
        "t-" + task.uuidString.prefix(8).lowercased()
    }

    static func text(_ value: String, limit: Int = textLimit) -> Field {
        .string(cut(value, limit: limit))
    }

    static func int(_ value: Int) -> Field { .int(Int64(value)) }

    static func ms(since start: ContinuousClock.Instant) -> Field {
        let d = start.duration(to: .now).components
        return .int(d.seconds * 1000 + d.attoseconds / 1_000_000_000_000_000)
    }

    /// `value` cut to `limit` UTF-8 bytes at a character boundary, saying how much was left out.
    static func cut(_ value: String, limit: Int) -> String {
        guard value.utf8.count > limit else { return value }
        var kept = ""
        var used = 0
        for character in value {
            let size = character.utf8.count
            guard used + size <= limit else { break }
            kept.append(character)
            used += size
        }
        return kept + "…[\(value.utf8.count - used) more bytes]"
    }
}

/// A web session that records what it was asked and how it went (spec §7.3 `web`). Only made in
/// a telemetry build (`WebSessions` checks `DebugTelemetry.isCompiledIn`).
struct TelemetryWebSession: WebSession {
    let base: any WebSession
    let taskID: UUID

    var searchProvider: String { base.searchProvider }

    func search(_ query: WebQuery) async throws -> [WebResult] {
        let start = ContinuousClock.now
        do {
            let results = try await base.search(query)
            EngineTelemetry.record(
                .web,
                "search",
                task: taskID,
                fields: [
                    "query": EngineTelemetry.text(query.text),
                    "provider": .string(base.searchProvider),
                    "results": EngineTelemetry.int(results.count), "ms": EngineTelemetry.ms(since: start),
                ]
            )
            return results
        } catch {
            failed("search", error, start, ["query": EngineTelemetry.text(query.text)])
            throw error
        }
    }

    func fetch(_ url: WebURL) async throws -> WebPage {
        let start = ContinuousClock.now
        do {
            let page = try await base.fetch(url)
            EngineTelemetry.record(
                .web,
                "fetch",
                task: taskID,
                fields: [
                    "url": EngineTelemetry.text(url.url.absoluteString),
                    "ms": EngineTelemetry.ms(since: start),
                    "status": EngineTelemetry.int(page.status ?? 0),
                    "bytes": EngineTelemetry.int(page.markdown.utf8.count),
                ]
            )
            return page
        } catch {
            failed("fetch", error, start, ["url": EngineTelemetry.text(url.url.absoluteString)])
            throw error
        }
    }

    func screenshot(_ url: WebURL) async throws -> WebScreenshot {
        let start = ContinuousClock.now
        do {
            let shot = try await base.screenshot(url)
            EngineTelemetry.record(
                .web,
                "screenshot",
                task: taskID,
                fields: [
                    "url": EngineTelemetry.text(url.url.absoluteString),
                    "ms": EngineTelemetry.ms(since: start),
                ]
            )
            return shot
        } catch {
            failed("screenshot", error, start, ["url": EngineTelemetry.text(url.url.absoluteString)])
            throw error
        }
    }

    func close() async {
        await base.close()
    }

    private func failed(
        _ what: String,
        _ error: any Error,
        _ start: ContinuousClock.Instant,
        _ fields: [String: EngineTelemetry.Field]
    ) {
        var all = fields
        all["ms"] = EngineTelemetry.ms(since: start)
        all["error"] = EngineTelemetry.text(AgentLoop.reason(error))
        all["errorType"] = .string(String(describing: type(of: error)))
        EngineTelemetry.record(.web, what + "_failed", task: taskID, fields: all)
    }
}
