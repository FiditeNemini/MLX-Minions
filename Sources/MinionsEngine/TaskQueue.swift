import Foundation
import MinionsCore
import MinionsTelemetry
import os

// RT-011, ST-009: drains queued tasks through the agent loop, oldest first, a few at a time. The
// model serialises generations itself (`SingleFlight`), so concurrency here only overlaps tool
// work. A task is run only from `queued`, which the loop leaves at once; nothing is ever replayed.

public actor TaskQueue {
    private static let log = Logger(subsystem: "com.willdee.minions", category: "queue")

    private let loop: AgentLoop
    private var maxConcurrent: Int
    private let coordinator: TaskCoordinator
    private var active: [UUID: Task<Void, Never>] = [:]
    private var signal: AsyncStream<Void>.Continuation?
    private var drain: Task<Void, Never>?

    public init(loop: AgentLoop, maxConcurrent: Int = 3, coordinator: TaskCoordinator = TaskCoordinator()) {
        self.loop = loop
        self.maxConcurrent = max(1, maxConcurrent)
        self.coordinator = coordinator
    }

    /// Running tasks that hold a slot: those parked on a subtask (RT-014) do not.
    private var busy: Int { active.keys.filter { !coordinator.parked.contains($0) }.count }

    public var runningCount: Int { active.count }

    public var stores: EngineStores { loop.stores }

    // MARK: Pause All Agents (D-065)

    /// The switch the loop holds tool calls at; the scheduler reads it too.
    public nonisolated var pauseGate: PauseGate { loop.pause }

    public var isPaused: Bool { loop.pause.isPaused }

    /// D-070: the risky-call mode and pending approvals (nil: stop mode).
    public nonisolated var approvals: RiskyCallApprovals? { loop.approvals }

    /// Stops new turns for every task: running ones finish the turn they are in and hold its tool
    /// calls; queued ones stay queued. Audited. Returns false when already paused.
    @discardableResult
    public func pauseAll(by actor: AuditActor = .user) async throws -> Bool {
        // Paused first: if the audit write fails the agents are still held, which is the safe side.
        guard loop.pause.pause() else { return false }
        Self.log.notice("all agents paused (\(self.active.count) running)")
        EngineTelemetry.record(.scheduler, "paused", fields: ["running": EngineTelemetry.int(active.count)])
        try await loop.stores.audit.append(
            AuditDraft(
                actor: actor,
                action: .agentsPaused,
                detail: try AuditDetail(["running": .int(Int64(active.count))])
            )
        )
        return true
    }

    /// Releases held tool calls and lets queued tasks start again. Audited.
    @discardableResult
    public func resumeAll(by actor: AuditActor = .user) async throws -> Bool {
        let since = loop.pause.pausedSince
        guard loop.pause.resume() else { return false }
        signal?.yield()
        let seconds = since.map { Int64(max(0, Date().timeIntervalSince($0))) } ?? 0
        Self.log.notice("all agents resumed after \(seconds) s")
        EngineTelemetry.record(
            .scheduler,
            "resumed",
            fields: ["running": EngineTelemetry.int(active.count), "seconds": .int(seconds)]
        )
        try await loop.stores.audit.append(
            AuditDraft(
                actor: actor,
                action: .agentsResumed,
                detail: try AuditDetail(["running": .int(Int64(active.count)), "seconds": .int(seconds)])
            )
        )
        return true
    }

    /// BUG-01 (D-111): Pause All Agents outlives a quit. Call at launch, before `start()`: when the
    /// newest pause switch in the audit log is a pause, the agents start paused again (from that
    /// time), and the carry-over is audited. Returns whether the agents are paused now.
    @discardableResult
    public func restorePause(by actor: AuditActor = .system) async throws -> Bool {
        let audit = loop.stores.audit
        let paused = try await audit.entries(
            matching: AuditFilter(action: .agentsPaused),
            before: nil,
            limit: 1
        )
        guard let last = paused.first else { return loop.pause.isPaused }
        let resumed = try await audit.entries(
            matching: AuditFilter(action: .agentsResumed),
            before: nil,
            limit: 1
        )
        if let resumedLast = resumed.first, resumedLast.sequence > last.sequence {
            return loop.pause.isPaused
        }
        // A carried-over pause records when the user paused (`sinceMs`), so every later launch
        // still shows that time, not the time the app last opened.
        var sinceMs = last.timestampMs
        if case .int(let original)? = last.detail.values["sinceMs"] { sinceMs = original }
        let since = Date(timeIntervalSince1970: TimeInterval(sinceMs) / 1000)
        guard loop.pause.pause(at: since) else { return true }
        Self.log.notice("agents start paused: the last switch before this launch was Pause")
        EngineTelemetry.record(.scheduler, "pause_restored", fields: ["sinceMs": .int(sinceMs)])
        try await audit.append(
            AuditDraft(
                actor: actor,
                action: .agentsPaused,
                detail: try AuditDetail([
                    "running": .int(0), "restored": .bool(true), "sinceMs": .int(sinceMs),
                ])
            )
        )
        return true
    }

    /// Begins draining. Safe to call twice.
    public func start() {
        guard drain == nil else { return }
        let (stream, continuation) = AsyncStream.makeStream(
            of: Void.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        signal = continuation
        coordinator.onWake { [weak self] in Task { await self?.enqueueHint() } }
        continuation.yield()
        Self.log.info("task queue started (max \(self.maxConcurrent) at once)")
        EngineTelemetry.record(
            .scheduler,
            "started",
            fields: ["max": EngineTelemetry.int(maxConcurrent), "paused": .bool(loop.pause.isPaused)]
        )
        drain = Task {
            for await _ in stream { await self.fill() }
        }
    }

    /// How many tasks run at once (Settings ▸ Models). Raising it starts queued tasks now;
    /// lowering it lets running ones finish.
    public func setMaxConcurrent(_ limit: Int) {
        maxConcurrent = max(1, min(limit, 16))
        Self.log.info("tasks at once: \(self.maxConcurrent)")
        signal?.yield()
    }

    public var concurrencyLimit: Int { maxConcurrent }

    /// Call after creating or answering a task.
    public func enqueueHint() {
        signal?.yield()
    }

    /// Cancels a running task through its Swift task, or moves a queued or waiting one straight to
    /// `cancelled`. Finished tasks are left alone.
    public func cancel(taskID: UUID) async throws {
        // A cancelled task's subtasks have no one left to answer to (one level deep by rule).
        for child in try await loop.stores.tasks.children(of: taskID) where !child.state.isTerminal {
            try await cancelOne(child.id)
        }
        try await cancelOne(taskID)
    }

    private func cancelOne(_ taskID: UUID) async throws {
        EngineTelemetry.record(
            .scheduler,
            "cancel",
            task: taskID,
            fields: ["running": .bool(active[taskID] != nil)]
        )
        if let running = active[taskID] {
            running.cancel()
            return
        }
        guard let task = try await loop.stores.tasks.task(id: taskID), !task.state.isTerminal else { return }
        do {
            _ = try await loop.stores.lifecycle.move(taskID: taskID, to: .cancelled, by: .user)
            // A task cancelled while it waited on the user still holds its sandbox.
            await loop.endSandbox(taskID)
        } catch TaskStoreError.illegalTransition {
            // It started in the meantime: cancel the run instead.
            active[taskID]?.cancel()
        }
    }

    /// Creates a queued task and wakes the queue. Refuses grants the agent may not hold: the
    /// registry would ignore them anyway, but the user should hear about it at submit.
    @discardableResult
    public func submit(_ new: NewTask, by actor: AuditActor = .user) async throws -> TaskRecord {
        guard let agent = try await loop.stores.agents.agent(id: new.agentID) else {
            throw TaskStoreError.agentNotFound(new.agentID)
        }
        try Self.checkGrants(new.grants, allowed: agent.allowedCapabilities, agent: agent.name)
        try await checkWebSwitch(new.grants)
        let task = try await loop.stores.lifecycle.create(new, by: actor)
        EngineTelemetry.record(
            .scheduler,
            "submitted",
            task: task.id,
            agent: agent.id,
            fields: [
                "grants": .string(task.grants.map(\.rawValue).sorted().joined(separator: ",")),
                "parent": .string(task.parentID?.uuidString ?? ""),
                "paused": .bool(loop.pause.isPaused), "running": EngineTelemetry.int(active.count),
            ]
        )
        enqueueHint()
        return task
    }

    /// RT-013: continues a finished task with the user's follow-up, as a new queued task that
    /// starts from the earlier conversation (`ContinuationHistory.carry`). The earlier task is not
    /// changed. The new task runs from the agent as it is now (D-021), keeps the workspace folder, can
    /// read its artifacts, gets a fresh budget, and its grants (the earlier task's unless given)
    /// are checked against what the agent allows now. Refused for a task that
    /// is not finished, for a subtask, and for an empty or oversized follow-up.
    @discardableResult
    public func continueTask(_ request: ContinueTask, by actor: AuditActor = .user) async throws -> TaskRecord
    {
        let followUp = request.followUp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !followUp.isEmpty else { throw ContinuationError.emptyFollowUp }
        guard followUp.utf8.count <= TaskLimits.maxFollowUpBytes else {
            throw ContinuationError.followUpTooLarge(limit: TaskLimits.maxFollowUpBytes)
        }
        let stores = loop.stores
        guard let detail = try await stores.tasks.detail(id: request.taskID) else {
            throw TaskStoreError.taskNotFound(request.taskID)
        }
        let earlier = detail.task
        // Terminal states never change, so this check cannot go stale before the create.
        guard earlier.state.isTerminal else {
            throw ContinuationError.notFinished(taskID: earlier.id, state: earlier.state)
        }
        guard earlier.parentID == nil else { throw ContinuationError.subtask(earlier.id) }
        guard let live = try await stores.agents.agent(id: earlier.agentID) else {
            throw TaskStoreError.agentNotFound(earlier.agentID)
        }
        let grants = request.grants ?? earlier.grants
        // D-021: the agent as it is now decides. Earlier grants it no longer allows are refused,
        // not dropped (as D-020), so the user sees it and chooses the grants.
        try Self.checkGrants(
            grants,
            allowed: live.allowedCapabilities,
            agent: live.name
        )
        try await checkWebSwitch(grants)

        var conversation = detail.messages.map(\.chatMessage)
        if conversation.isEmpty {
            // It stopped before its first turn was stored: start from what it was asked.
            conversation = [ChatMessage(role: .user, content: earlier.request)]
            if let answer = earlier.finalAnswer {
                conversation.append(ChatMessage(role: .assistant, content: answer))
            }
        }
        let carried = try ContinuationHistory.carry(conversation, followUp: followUp)

        // Artifacts are keyed by task: let the new task read what the earlier one owned or was
        // given (which, along a chain, includes everything before it). Granted before the task
        // exists, so its first tool call already sees them.
        var shared = Set<UUID>()
        for record in try await stores.artifacts.list(taskID: earlier.id)
            + stores.artifacts.granted(toTask: earlier.id)
        where shared.insert(record.id).inserted {
            try await stores.artifacts.grant(artifactID: record.id, toTask: request.id)
        }

        let task = try await stores.lifecycle.create(
            NewTask(
                id: request.id,
                agentID: earlier.agentID,
                request: followUp,
                grants: grants,
                budget: request.budget,
                workspace: earlier.workspace,
                continuesTaskID: earlier.id,
                history: carried.messages,
                images: request.images
            ),
            by: actor
        )
        Self.log.info(
            "task \(task.id.uuidString) continues \(earlier.id.uuidString): \(carried.messages.count) message(s) carried, \(carried.omitted) omitted, \(carried.shortened) shortened, \(carried.placeholders) unfinished call(s) closed, \(carried.orphans) stray result(s) dropped"
        )
        if carried.changed {
            // The recorded marker: the task's own log says what the model was not shown.
            _ = try await stores.tasks.appendStep(
                taskID: task.id,
                NewTaskStep(
                    kind: .note,
                    content: "Continues an earlier task. Carried \(carried.messages.count) earlier messages; "
                        + "left out \(carried.omitted) from the middle to fit, shortened \(carried.shortened) long "
                        + "tool results, closed \(carried.placeholders) unfinished tool calls, dropped "
                        + "\(carried.orphans) stray tool results."
                )
            )
        }
        enqueueHint()
        return task
    }

    /// ST-004: the app-wide web switch. Off closes every task's web session at once; tasks that
    /// hold a web grant then fail their web calls closed.
    public func setWebAccess(_ on: Bool) async {
        await loop.webSessions?.setEnabled(on)
    }

    /// ST-004: a web grant needs the app-wide web switch on (and a loop that has web sessions).
    private func checkWebSwitch(_ grants: Set<Capability>) async throws {
        // D-056: onion sites are opened by web_fetch, so the Onion grant needs it.
        if grants.contains(.webOnion), !grants.contains(.webFetch) {
            throw TaskStoreError.invalid("The Onion grant needs the Web grant on the same task.")
        }
        guard !grants.isDisjoint(with: [.webSearch, .webFetch, .webOnion]) else { return }
        guard let web = loop.webSessions, await web.isEnabled else {
            throw TaskStoreError.invalid("Web access is switched off, so a task cannot be given a web grant.")
        }
    }

    private static func checkGrants(_ grants: Set<Capability>, allowed: Set<Capability>, agent: String) throws
    {
        let excess = grants.subtracting(allowed)
        guard excess.isEmpty else {
            let names = excess.map(\.rawValue).sorted().joined(separator: ", ")
            throw TaskStoreError.invalid("\(agent) may not be granted: \(names).")
        }
    }

    /// The user's reply to a waiting task: stored, requeued, and the queue is woken.
    @discardableResult
    public func answer(taskID: UUID, text: String) async throws -> TaskRecord {
        let task = try await loop.answer(taskID: taskID, text: text)
        enqueueHint()
        return task
    }

    /// Quit (D-017): every running task becomes `failed` as interrupted, exactly as launch recovery
    /// would mark it after a crash, with its steps and messages kept. Nothing is cancelled as if the
    /// user had asked, and nothing restarts by itself. Queued tasks never started, so they stay queued
    /// (D-112).
    public func stop() async {
        guard let drain else { return }
        self.drain = nil
        coordinator.onWake(nil)
        signal?.finish()
        signal = nil
        drain.cancel()
        let running = active
        for (id, task) in running {
            // Marked first, so the run's own cancellation finds the task already settled.
            do {
                _ = try await loop.stores.lifecycle.interrupt(taskID: id)
            } catch TaskStoreError.illegalTransition {
                // It finished, or went waiting, in the meantime.
            } catch {
                Self.log.error("could not mark task \(id.uuidString) interrupted: \(AgentLoop.reason(error))")
            }
            task.cancel()
        }
        await drain.value
        for task in running.values { await task.value }
        // Tasks waiting on the user keep a sandbox between runs: none outlives the process.
        await loop.sandboxes?.closeAll()
        await loop.webSessions?.closeAll()
        Self.log.info("task queue stopped (\(running.count) interrupted)")
    }

    private func fill() async {
        // Telemetry only: why a queued task is not dispatched (paused, or every slot busy).
        if DebugTelemetry.isCompiledIn, drain != nil, loop.pause.isPaused || busy >= maxConcurrent,
            let waiting = try? await loop.stores.tasks.nextQueued(), active[waiting.id] == nil
        {
            EngineTelemetry.record(
                .scheduler,
                "held",
                task: waiting.id,
                fields: [
                    "reason": .string(loop.pause.isPaused ? "paused" : "no_slot"),
                    "busy": EngineTelemetry.int(busy), "max": EngineTelemetry.int(maxConcurrent),
                ]
            )
        }
        while drain != nil, busy < maxConcurrent, !loop.pause.isPaused {
            let next: TaskRecord?
            do {
                next = try await loop.stores.tasks.nextQueued()
            } catch {
                Self.log.error("could not read the task queue: \(String(describing: error))")
                return
            }
            // Re-check: the queue may have been stopped, or filled, while we waited.
            // A task we already started but that has not yet left `queued` waits for the next hint.
            guard drain != nil, busy < maxConcurrent, !loop.pause.isPaused, let next, active[next.id] == nil
            else { return }
            spawn(next.id)
        }
    }

    private func spawn(_ id: UUID) {
        EngineTelemetry.record(
            .scheduler,
            "dispatched",
            task: id,
            fields: ["busy": EngineTelemetry.int(busy), "max": EngineTelemetry.int(maxConcurrent)]
        )
        let loop = loop
        // No suspension between here and the assignment, so `finished` cannot run before it.
        active[id] = Task {
            do {
                try await loop.run(taskID: id, didStart: { Task { await self.enqueueHint() } })
            } catch {
                await self.failedToStart(id, error)
            }
            self.finished(id)
        }
    }

    private func finished(_ id: UUID) {
        active[id] = nil
        signal?.yield()
    }

    /// A run that threw before the task left `queued` would otherwise be picked again forever.
    private func failedToStart(_ id: UUID, _ error: any Error) async {
        Self.log.error("task \(id.uuidString) failed to run: \(AgentLoop.reason(error))")
        EngineTelemetry.record(
            .scheduler,
            "start_failed",
            task: id,
            fields: [
                "error": EngineTelemetry.text(AgentLoop.reason(error)),
                "errorType": .string(String(describing: type(of: error))),
            ]
        )
        guard let task = try? await loop.stores.tasks.task(id: id), task.state == .queued else { return }
        _ = try? await loop.stores.lifecycle.move(
            taskID: id,
            to: .failed,
            reason: nil,
            failureReason: "could not start: " + AgentLoop.reason(error),
            finalAnswer: nil,
            by: .system
        )
    }
}
