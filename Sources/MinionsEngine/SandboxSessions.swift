import Foundation
import MinionsCore
import MinionsTelemetry
import os

// ST-001: which task has which sandbox in this process. A task's sandbox is made on its first
// sandbox tool call (so a task that never runs a command never boots a VM), seeded with a bounded
// copy of its workspace folder, kept while the task runs or waits on the user, and destroyed when
// the task ends. Nothing here falls back to the host: an unavailable runtime is an error the
// caller reports.
//
// ST-002: with a copy store, the files that go into the sandbox are recorded first as the task's
// `WorkspaceCopy`, and what the task leaves is read back into it (`harvest`) before the task is
// seen to stop and before the sandbox is destroyed. That copy is all the review and the reviewed
// apply ever look at; nothing here writes to the user's folder.

public actor SandboxSessions {
    private static let log = Logger(subsystem: "com.willdee.minions", category: "sandbox")

    /// What a fresh sandbox was given. Counts only: no names, no content.
    public struct Start: Sendable, Equatable {
        public enum Workspace: Sendable, Equatable {
            /// The task has no workspace folder: the sandbox starts empty.
            case none
            /// The folder could not be read: the sandbox starts empty.
            case unreadable
            case copied(files: Int, skipped: Int, truncated: Bool)
            /// Put back from the task's own stored copy, as the task last left its files (the
            /// task went on in a new process, or its sandbox had to be replaced).
            case restored(files: Int)
        }

        public var workspace: Workspace
        /// Unapplied changes of the task this one continues that were copied in as well, and those
        /// that were not because the folder changed since.
        public var carried = 0
        public var notCarried = 0

        /// One line for the model, so it knows what it is standing in.
        public var notice: String {
            let opening = "A fresh sandbox was started for this task. "
            switch workspace {
            case .none: return opening + "It is empty: the task has no workspace folder."
            case .unreadable: return opening + "It is empty: the workspace folder could not be read."
            case .copied(let files, let skipped, let truncated):
                var text = opening + "\(files) workspace text file\(files == 1 ? "" : "s") copied in"
                if skipped > 0 {
                    text += "; \(skipped) left out (too large, not text, or a link)"
                }
                if truncated {
                    text +=
                        "; the copy stopped at its limit (\(WorkspaceSnapshot.maxFiles) files, "
                        + "\(WorkspaceSnapshot.maxTotalBytes / (1024 * 1024)) MiB)"
                }
                text += ". Hidden and build paths are never copied."
                if carried > 0 {
                    text +=
                        " \(carried) file change\(carried == 1 ? "" : "s") from the earlier task "
                        + "\(carried == 1 ? "is" : "are") included: the user has not applied "
                        + "\(carried == 1 ? "it" : "them") to the folder yet."
                }
                if notCarried > 0 {
                    text +=
                        " \(notCarried) earlier change\(notCarried == 1 ? " was" : "s were") left out "
                        + "because the user changed \(notCarried == 1 ? "that file" : "those files") since."
                }
                return text
            case .restored(let files):
                return opening
                    + "\(files) file\(files == 1 ? "" : "s") restored from this task's saved copy of the workspace, as the task last left them."
            }
        }
    }

    public struct Opened: Sendable {
        public var sandbox: any TaskSandbox
        /// Set on the call that made the sandbox, nil when the task already had one.
        public var started: Start?
    }

    /// Sees a task's sandbox just before it is destroyed (reviewed apply and the benchmark read
    /// the files out here). Must not throw; the sandbox is destroyed whatever it does.
    public typealias Harvest = @Sendable (UUID, any TaskSandbox) async -> Void

    public nonisolated let runtime: any SandboxRuntime
    private let beforeDestroy: Harvest?
    /// Where workspace copies are kept, and the tasks (to find the task a follow-up continues).
    /// Without them a sandbox is still seeded from the folder, and nothing can be reviewed.
    private let copies: (any WorkspaceCopyStore)?
    private let tasks: (any TaskStore)?
    private var live: [UUID: Task<any TaskSandbox, Error>] = [:]
    /// Tasks whose sandbox was handed out since their copy was last brought up to date.
    private var unsaved: Set<UUID> = []

    public init(
        runtime: any SandboxRuntime,
        copies: (any WorkspaceCopyStore)? = nil,
        tasks: (any TaskStore)? = nil,
        beforeDestroy: Harvest? = nil
    ) {
        self.runtime = runtime
        self.copies = copies
        self.tasks = tasks
        self.beforeDestroy = beforeDestroy
    }

    /// Task ids with a sandbox, or one being made.
    public var openTaskIDs: Set<UUID> { Set(live.keys) }

    /// The task's sandbox, made and seeded from `workspace` on first use. Fails with
    /// `MinionsError.sandboxUnavailable` when the runtime can't run.
    public func open(taskID: UUID, workspace: URL?, image: SandboxImage? = nil) async throws -> Opened {
        // Whoever asks is about to use it: what it holds may differ from the stored copy.
        unsaved.insert(taskID)
        if let existing = live[taskID] {
            return Opened(sandbox: try await existing.value, started: nil)
        }
        let runtime = runtime
        let source = Source(taskID: taskID, workspace: workspace, copies: copies, tasks: tasks)
        let started = OSAllocatedUnfairLock<Start?>(initialState: nil)
        // Its own task: a caller cancelled halfway must not leave a half-seeded sandbox behind
        // that nobody owns. `close` waits for it and then destroys what it made.
        let creation = Task { () throws -> any TaskSandbox in
            Self.log.info("starting a sandbox for task \(taskID.uuidString, privacy: .public)")
            let clock = ContinuousClock.now
            let sandbox: any TaskSandbox
            do {
                sandbox = try await runtime.create(taskID: taskID, image: image)
            } catch {
                EngineTelemetry.record(
                    .sandbox,
                    "create_failed",
                    task: taskID,
                    fields: [
                        "image": .string(image.map { String(describing: $0) } ?? "default"),
                        "error": EngineTelemetry.text(AgentLoop.reason(error)),
                        "errorType": .string(String(describing: type(of: error))),
                        "ms": EngineTelemetry.ms(since: clock),
                    ]
                )
                throw error
            }
            EngineTelemetry.record(
                .sandbox,
                "created",
                task: taskID,
                fields: [
                    "image": .string(image.map { String(describing: $0) } ?? "default"),
                    "ms": EngineTelemetry.ms(since: clock),
                ]
            )
            do {
                let seeded = ContinuousClock.now
                let start = try await Self.seed(sandbox, from: source)
                started.withLock { $0 = start }
                EngineTelemetry.record(
                    .sandbox,
                    "seeded",
                    task: taskID,
                    fields: [
                        "ms": EngineTelemetry.ms(since: seeded), "start": .string(String(describing: start)),
                    ]
                )
                return sandbox
            } catch {
                EngineTelemetry.record(
                    .sandbox,
                    "seed_failed",
                    task: taskID,
                    fields: ["error": EngineTelemetry.text(AgentLoop.reason(error))]
                )
                try? await sandbox.destroy()
                throw error
            }
        }
        live[taskID] = creation
        do {
            let sandbox = try await creation.value
            return Opened(sandbox: sandbox, started: started.withLock { $0 })
        } catch {
            // Only if it is still ours: `close` may have taken it meanwhile.
            if live[taskID] == creation { live[taskID] = nil }
            throw error
        }
    }

    /// After a sandbox was replaced (a command timed out and it could not be recovered): put the
    /// task's files back, from its stored copy when it has one (as last harvested), else from the
    /// folder. What the task wrote since is gone.
    public func reseed(taskID: UUID, workspace: URL?) async throws -> Start {
        guard let existing = live[taskID] else { throw SandboxError.noSandbox(taskID) }
        EngineTelemetry.record(.sandbox, "reseed", task: taskID)
        return try await Self.seed(
            try await existing.value,
            from: Source(taskID: taskID, workspace: workspace, copies: copies, tasks: tasks)
        )
    }

    /// ST-002: reads what the task left in its sandbox into its stored copy, so the user can
    /// review it. The loop calls this before a task is seen to finish or to wait; `close` calls it
    /// again in case that was skipped. Does nothing when the sandbox was not used since the last
    /// time. Never throws: a failure is logged and the copy keeps what it had.
    public func harvest(taskID: UUID) async {
        guard unsaved.contains(taskID), let creation = live[taskID],
            let sandbox = try? await creation.value
        else { return }
        unsaved.remove(taskID)
        let clock = ContinuousClock.now
        let saved = await Self.save(sandbox, to: copies, taskID: taskID)
        if !saved { unsaved.insert(taskID) }
        EngineTelemetry.record(
            .sandbox,
            "harvested",
            task: taskID,
            fields: ["saved": .bool(saved), "ms": EngineTelemetry.ms(since: clock)]
        )
    }

    /// Destroys the task's sandbox, if it has one. Never throws: a failure is logged, and launch
    /// recovery removes whatever is left.
    public func close(taskID: UUID) async {
        guard let creation = live.removeValue(forKey: taskID) else { return }
        let pending = unsaved.remove(taskID) != nil
        guard let sandbox = try? await creation.value else { return }
        if pending { _ = await Self.save(sandbox, to: copies, taskID: taskID) }
        await beforeDestroy?(taskID, sandbox)
        do {
            try await sandbox.destroy()
            Self.log.info("removed the sandbox of task \(taskID.uuidString, privacy: .public)")
            EngineTelemetry.record(
                .sandbox,
                "destroyed",
                task: taskID,
                fields: ["savedFirst": .bool(pending)]
            )
        } catch {
            EngineTelemetry.record(
                .sandbox,
                "destroy_failed",
                task: taskID,
                fields: ["error": EngineTelemetry.text(AgentLoop.reason(error))]
            )
            Self.log.error(
                "could not remove the sandbox of task \(taskID.uuidString, privacy: .public): \(AgentLoop.reason(error), privacy: .public)"
            )
        }
    }

    /// Destroys every sandbox this process holds (quit).
    public func closeAll() async {
        for id in Array(live.keys) { await close(taskID: id) }
    }

    /// What a sandbox is seeded from.
    private struct Source: Sendable {
        var taskID: UUID
        var workspace: URL?
        var copies: (any WorkspaceCopyStore)?
        var tasks: (any TaskStore)?
    }

    private static func seed(_ sandbox: any TaskSandbox, from source: Source) async throws -> Start {
        guard let workspace = source.workspace else { return Start(workspace: .none) }
        // The task already has a copy (it went on in a new process, or its sandbox was replaced):
        // its files as it last left them, not the folder's.
        if let own = try await source.copies?.copy(taskID: source.taskID) {
            log.info("restoring \(own.files.count) file(s) of the task's saved copy into the sandbox")
            try await write(own.files, to: sandbox)
            return Start(workspace: .restored(files: own.files.count))
        }
        guard let snapshot = WorkspaceSnapshot.read(workspace) else {
            return Start(workspace: .unreadable)
        }
        var copy = WorkspaceCopy(taskID: source.taskID, snapshot: snapshot)
        var start = Start(
            workspace: .copied(
                files: copy.baseline.count,
                // Read but never part of a copy (a build folder the read-only tools would show).
                skipped: snapshot.skipped + snapshot.files.count - copy.baseline.count,
                truncated: snapshot.truncated
            )
        )
        if let copies = source.copies {
            if let earlier = try await earlierCopy(of: source) {
                (start.carried, start.notCarried) = copy.carry(from: earlier)
            }
            // Recorded before a byte goes in: whatever the task then does is a change against it.
            try await copies.save(copy)
        }
        log.info(
            "copying \(copy.files.count) workspace file(s), \(snapshot.totalBytes) bytes read, into the sandbox"
        )
        try await write(copy.files, to: sandbox)
        return start
    }

    private static func write(_ files: [String: String], to sandbox: any TaskSandbox) async throws {
        var batch: [SandboxPath: Data] = [:]
        for (path, text) in files { batch[try SandboxPath(path)] = Data(text.utf8) }
        try await sandbox.writeFiles(batch)
    }

    /// The copy of the nearest earlier task this one continues that has one (a follow-up in
    /// between may never have used its sandbox).
    private static func earlierCopy(of source: Source) async throws -> WorkspaceCopy? {
        guard let copies = source.copies, let tasks = source.tasks else { return nil }
        var next = try await tasks.task(id: source.taskID)?.continuesTaskID
        var hops = 0
        while let id = next, hops < 64 {
            if let copy = try await copies.copy(taskID: id) { return copy }
            next = try await tasks.task(id: id)?.continuesTaskID
            hops += 1
        }
        return nil
    }

    /// Reads the sandbox into the task's stored copy. False when it could not be done (the copy
    /// keeps what it had). A task without a copy (no workspace, or no store) has nothing to save.
    private static func save(
        _ sandbox: any TaskSandbox,
        to copies: (any WorkspaceCopyStore)?,
        taskID: UUID
    ) async -> Bool {
        guard let copies else { return true }
        do {
            guard try await copies.copy(taskID: taskID) != nil else { return true }
            guard let harvest = await read(sandbox) else {
                log.error(
                    "could not list the sandbox of task \(taskID.uuidString, privacy: .public): its copy keeps what it had"
                )
                return false
            }
            let saved = try await copies.update(taskID: taskID) { $0.harvest(harvest) }
            log.info(
                "task \(taskID.uuidString, privacy: .public): \(saved?.review.files.count ?? 0) changed file(s) in its copy"
            )
            return true
        } catch {
            log.error(
                "could not save the copy of task \(taskID.uuidString, privacy: .public): \(AgentLoop.reason(error), privacy: .public)"
            )
            return false
        }
    }

    /// What is in the sandbox now, for a harvest. Nil when it cannot even be listed. Paths a copy
    /// never holds are counted, not read.
    static func read(_ sandbox: any TaskSandbox) async -> SandboxHarvest? {
        guard let listing = try? await sandbox.listFiles() else { return nil }
        let wanted = listing.files.filter { WorkspaceCopy.isAllowed($0.description) }
        var harvest = SandboxHarvest(
            notAllowed: listing.files.count - wanted.count,
            complete: !listing.truncated
        )
        guard wanted.count <= WorkspaceSnapshot.maxFiles else {
            harvest.overflow = true
            return harvest
        }
        guard let read = try? await sandbox.readFiles(wanted, maxBytes: WorkspaceSnapshot.maxFileBytes) else {
            return nil
        }
        for path in wanted {
            switch read[path] {
            case .success(let data):
                if !data.contains(0), let text = String(data: data, encoding: .utf8) {
                    harvest.files[path.description] = text
                } else {
                    harvest.unreadable.insert(path.description)
                }
            case .failure(.fileNotFound):
                break  // Removed between the listing and the read: gone.
            case .failure, nil:
                harvest.unreadable.insert(path.description)
            }
        }
        return harvest
    }

    /// The sandbox's UTF-8 text files by path, within the workspace copy's limits. Best effort: a
    /// file that cannot be read is left out (the benchmark's checks read these).
    public static func textFiles(in sandbox: any TaskSandbox) async -> [String: String] {
        guard let listing = try? await sandbox.listFiles() else { return [:] }
        let paths = Array(listing.files.prefix(WorkspaceSnapshot.maxFiles))
        guard let read = try? await sandbox.readFiles(paths, maxBytes: WorkspaceSnapshot.maxFileBytes) else {
            return [:]
        }
        var files: [String: String] = [:]
        for (path, result) in read {
            guard case .success(let data) = result, let text = String(data: data, encoding: .utf8) else {
                continue
            }
            files[path.description] = text
        }
        return files
    }
}
