import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXVLM
import os

private let batchLog = Logger(subsystem: "com.willdee.minions", category: "batch")

/// D-038 (trial/batching): continuous batched decoding for one loaded model, on upstream's
/// `BatchTokenIterator` (mlx-swift-lm #773…#785, local merge).
///
/// Each generation prefills its own prompt (up to its last 512-token boundary, in its own task,
/// with the prompt cache as before) and then joins the running batch with the rest; one driver
/// thread decodes one token for every row per step. Each row keeps its own detokenizer, reasoning
/// split and tool-call parser (upstream's `TextToolTokenLoopHandler`), so a row streams exactly
/// the events a one-at-a-time generation would. Cancelling a row removes it at the next step.
///
/// Admission: a row joins only if the batch's padded KV caches still fit in free GPU memory
/// (rows are left-padded to the longest); otherwise it waits for rows to leave. An empty batch
/// always takes a row.
final class BatchDriver: @unchecked Sendable {
    /// What a finished row reports.
    struct Outcome: Sendable {
        var completionTokens = 0
        var decodeSeconds: Double = 0
        var error: (any Error)?
    }

    /// A generation waiting to join or decoding.
    private final class Row {
        let ticket: Int
        var prompt: [Int]
        var cache: [KVCache]?
        let maxTokens: Int
        let sampler: LogitSampler
        let processor: LogitProcessor?
        var handler: TextToolTokenLoopHandler
        let output: AsyncStream<Generation>.Continuation
        let done: CheckedContinuation<Outcome, Never>
        /// Tokens in the row's KV cache (prompt fed so far + generated).
        var length: Int
        var id: Int?
        var outcome = Outcome()
        var joined = Date()

        init(
            ticket: Int,
            prompt: [Int],
            cache: [KVCache]?,
            cachedTokens: Int,
            maxTokens: Int,
            sampler: LogitSampler,
            processor: LogitProcessor?,
            handler: TextToolTokenLoopHandler,
            output: AsyncStream<Generation>.Continuation,
            done: CheckedContinuation<Outcome, Never>
        ) {
            self.ticket = ticket
            self.prompt = prompt
            self.cache = cache
            self.maxTokens = maxTokens
            self.sampler = sampler
            self.processor = processor
            self.handler = handler
            self.output = output
            self.done = done
            self.length = cachedTokens + prompt.count
        }
    }

    private let model: any LanguageModel
    private let stopTokens: Set<Int>
    private let bytesPerToken: Int
    private let lock = NSLock()
    private var waiting: [Row] = []
    private var active: [Int: Row] = [:]  // by iterator id
    private var cancelled: Set<Int> = []  // tickets
    private var nextTicket = 0
    private var running = false

    /// Rows decoding now (for logs and checks).
    var rowCount: Int { lock.withLock { active.count } }

    init(model: any LanguageModel, stopTokens: Set<Int>, bytesPerToken: Int) {
        self.model = model
        self.stopTokens = stopTokens
        self.bytesPerToken = bytesPerToken
    }

    /// Whether this loaded model can decode rows together through this driver.
    static func supports(_ model: any LanguageModel) -> Bool {
        model is Qwen4VLModel || model is MLXLLM.Qwen35Model || model is Inkling2
            || model is BatchDecodableModel
    }

    /// Joins the batch with `prompt` (the tokens not yet in `cache`). Returns the row's events
    /// and, once it ends, its outcome; `cancel` removes it.
    func submit(
        prompt: [Int],
        cache: [KVCache]?,
        cachedTokens: Int,
        maxTokens: Int,
        sampler: LogitSampler,
        processor: LogitProcessor?,
        handler: TextToolTokenLoopHandler
    ) -> (events: AsyncStream<Generation>, ticket: Int, outcome: Task<Outcome, Never>) {
        let (events, output) = AsyncStream<Generation>.makeStream()
        let ticket = lock.withLock {
            nextTicket += 1
            return nextTicket
        }
        let parts = RowParts(
            prompt: prompt,
            cache: cache,
            cachedTokens: cachedTokens,
            maxTokens: maxTokens,
            sampler: sampler,
            processor: processor,
            handler: handler
        )
        let outcome = Task { [self] in
            await withCheckedContinuation { (done: CheckedContinuation<Outcome, Never>) in
                enqueue(parts, ticket: ticket, output: output, done: done)
            }
        }
        return (events, ticket, outcome)
    }

    /// A row's non-Sendable parts, handed once to the driver thread.
    private struct RowParts: @unchecked Sendable {
        let prompt: [Int]
        let cache: [KVCache]?
        let cachedTokens: Int
        let maxTokens: Int
        let sampler: LogitSampler
        let processor: LogitProcessor?
        let handler: TextToolTokenLoopHandler
    }

    private func enqueue(
        _ parts: RowParts,
        ticket: Int,
        output: AsyncStream<Generation>.Continuation,
        done: CheckedContinuation<Outcome, Never>
    ) {
        let row = Row(
            ticket: ticket,
            prompt: parts.prompt,
            cache: parts.cache,
            cachedTokens: parts.cachedTokens,
            maxTokens: parts.maxTokens,
            sampler: parts.sampler,
            processor: parts.processor,
            handler: parts.handler,
            output: output,
            done: done
        )
        let start = lock.withLock { () -> Bool in
            waiting.append(row)
            if running { return false }
            running = true
            return true
        }
        if start {
            let thread = Thread { [self] in loop() }
            thread.name = "minions.batch"
            thread.stackSize = 8 << 20
            thread.start()
        }
    }

    /// Removes the row at its next step (or before it joins).
    func cancel(_ ticket: Int) {
        lock.withLock { _ = cancelled.insert(ticket) }
    }

    // MARK: The driver thread

    private func loop() {
        var iterator = BatchTokenIterator(
            model: model,
            stopTokens: stopTokens,
            maxTokens: .max,
            prefill: PrefillParameters(stepSize: PromptCacheStore.step, chunking: .remainder)
        )
        while true {
            // Joins, cancels, or the end.
            var ending: [Row] = []
            let proceed: Bool = lock.withLock {
                // Cancelled rows: queued ones never join; decoding ones leave now.
                if !cancelled.isEmpty {
                    waiting.removeAll { row in
                        guard cancelled.contains(row.ticket) else { return false }
                        ending.append(row)
                        return true
                    }
                    let leaving = active.values.filter { cancelled.contains($0.ticket) }
                    if !leaving.isEmpty {
                        iterator.remove(leaving.compactMap(\.id))
                        for row in leaving {
                            active[row.id!] = nil
                            ending.append(row)
                        }
                    }
                    cancelled.subtract(ending.map(\.ticket))
                }
                while let row = waiting.first, admits(row) {
                    waiting.removeFirst()
                    let id = iterator.insert(
                        prompt: row.prompt,
                        maxTokens: row.maxTokens,
                        cache: row.cache,
                        sampler: row.sampler,
                        processor: row.processor
                    )
                    row.id = id
                    row.cache = nil
                    row.joined = Date()
                    active[id] = row
                    batchLog.info("row joined: \(self.active.count, privacy: .public) decoding")
                }
                if active.isEmpty && waiting.isEmpty {
                    running = false
                    return false
                }
                return true
            }
            for row in ending { finish(row) }
            guard proceed else { return }

            let events: [BatchEvent]?
            do {
                events = try autoreleasepool { try iterator.next() }
            } catch {
                // A batched forward failed: every row ends with the error.
                batchLog.error("batched step failed: \(error.localizedDescription, privacy: .public)")
                let rows = lock.withLock { () -> [Row] in
                    let rows = Array(active.values)
                    iterator.remove(rows.compactMap(\.id))
                    active.removeAll()
                    return rows
                }
                for row in rows {
                    row.outcome.error = error
                    finish(row)
                }
                continue
            }
            guard let events else { continue }
            for event in events { handle(event, iterator: &iterator) }
        }
    }

    /// Admission (D-038): the empty batch takes anything; otherwise the batch's padded caches
    /// after this row joins must fit in the free GPU memory, with room for each row to grow.
    private func admits(_ row: Row) -> Bool {
        guard !active.isEmpty, bytesPerToken > 0 else { return true }
        let reserve = 1024  // tokens of growth per row
        let longest = max(active.values.map(\.length).max() ?? 0, row.length)
        let rows = active.count + 1
        let now = active.values.reduce(0) { $0 + $1.length } * bytesPerToken
        let after = rows * (longest + reserve) * bytesPerToken
        let free = GPU.memoryLimit - GPU.activeMemory - (1 << 30)
        return after - now <= free
    }

    private func handle(_ event: BatchEvent, iterator: inout BatchTokenIterator) {
        guard let row = lock.withLock({ active[event.id] }) else { return }
        switch event {
        case .prefill:
            break
        case .token(let id, let token):
            iterator.recordEmittedToken(id: id, token: token)
            row.length += 1
            row.outcome.completionTokens += 1
            let disposition = row.handler.onToken(token, logProbabilities: nil) { generation in
                row.output.yield(generation)
                return true
            }
            if case .more = disposition { return }
            // The handler stopped the row (a stop string or a complete tool call policy).
            lock.withLock {
                iterator.remove([id])
                active[id] = nil
            }
            finish(row)
        case .finished(let id, _, let stopToken):
            if let stopToken {
                _ = row.handler.onStopToken(stopToken, logProbabilities: nil) { generation in
                    row.output.yield(generation)
                    return true
                }
            }
            lock.withLock { active[id] = nil }
            finish(row)
        case .failed(let id, let error):
            row.outcome.error = error
            lock.withLock { active[id] = nil }
            finish(row)
        }
    }

    private func finish(_ row: Row) {
        _ = row.handler.onGenerationEnd { generation in
            row.output.yield(generation)
            return true
        }
        row.outcome.decodeSeconds = Date().timeIntervalSince(row.joined)
        row.output.finish()
        row.done.resume(returning: row.outcome)
    }
}
