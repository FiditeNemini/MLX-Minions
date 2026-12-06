import Foundation
import MinionsCore
import MinionsEngine
import MinionsPresentation

/// UAT 26 Nov: task management. Tasks are filed under projects (a label the user sets, renames
/// or clears) and finished tasks can be deleted. Both are audited (`task_moved`,
/// `project_saved`, `task_deleted`); details carry ids and names, never task content.
extension AppModel {
    /// Files a task under `project` (nil or blank: none). Returns nil when done, else why not.
    @discardableResult
    func setProject(_ taskID: UUID, _ project: String?) async -> String? {
        do {
            let task = try await engine.stores.tasks.setProject(taskID: taskID, canonicalProject(project))
            tasks.upsert(task)
            revisions[taskID, default: 0] += 1
            try await engine.stores.audit.append(
                AuditDraft(
                    actor: .user,
                    action: .taskMoved,
                    taskID: taskID,
                    detail: try AuditDetail(["project": task.project.map { .string($0) } ?? .null])
                )
            )
            return nil
        } catch {
            return AppModel.message(error)
        }
    }

    /// Renames a project on every task filed under it (nil or blank: unfiles them).
    func renameProject(_ name: String, to newName: String?) async -> String? {
        do {
            // D-125: renaming onto an existing project's spelling merges into it, as spelt there.
            let target = canonicalProject(newName, excluding: name)
            let changed = try await engine.stores.tasks.renameProject(name, to: target)
            let renamed = try TaskProject.normalize(target)
            for task in tasks.tasks where task.project == name {
                var task = task
                task.project = renamed
                tasks.upsert(task)
            }
            try await engine.stores.audit.append(
                AuditDraft(
                    actor: .user,
                    action: .projectSaved,
                    detail: try AuditDetail([
                        "from": .string(name),
                        "to": renamed.map { .string($0) } ?? .null,
                        "tasks": .int(Int64(changed)),
                    ])
                )
            )
            return nil
        } catch {
            return AppModel.message(error)
        }
    }

    /// D-125: `name` as an existing project spells it when they are the same project (case,
    /// accents, spacing, punctuation); otherwise `name` itself. Near misses are the UI's to offer.
    func canonicalProject(_ name: String?, excluding: String? = nil) -> String? {
        let others = tasks.projects.filter { $0 != excluding }
        if case .existing(let same) = ProjectNames.resolve(name, among: others) { return same }
        return name
    }

    /// Tasks filed under each project.
    var projectTaskCounts: [String: Int] {
        Dictionary(grouping: tasks.tasks.compactMap(\.project), by: { $0 }).mapValues(\.count)
    }

    /// D-125: files every task of `names` under `keeper` (one audited rename each).
    func mergeProjects(_ names: [String], into keeper: String) async -> String? {
        for name in names where name != keeper {
            if let problem = await renameProject(name, to: keeper) { return problem }
        }
        return nil
    }

    /// Deletes finished tasks with their steps, messages and workspace copies (subtasks are kept,
    /// unlinked). A running, queued or waiting task is skipped: cancel it first. Returns how many
    /// were deleted; problems are reported.
    @discardableResult
    func deleteTasks(_ ids: Set<UUID>) async -> Int {
        var deleted: Set<UUID> = []
        var skipped = 0
        for id in ids {
            guard let task = tasks.task(id), task.state.isTerminal else {
                skipped += 1
                continue
            }
            do {
                try await engine.stores.tasks.deleteTask(id: id)
                deleted.insert(id)
                try await engine.stores.audit.append(
                    AuditDraft(actor: .user, action: .taskDeleted, taskID: id)
                )
            } catch {
                report(error, doing: "delete the task")
            }
        }
        tasks.remove(deleted)
        if let selected = selectedTaskID, deleted.contains(selected) { selectedTaskID = nil }
        if skipped > 0 {
            actionProblem =
                "\(skipped) task\(skipped == 1 ? " is" : "s are") still running or waiting and \(skipped == 1 ? "was" : "were") kept. Cancel \(skipped == 1 ? "it" : "them") first."
        }
        return deleted.count
    }
}
