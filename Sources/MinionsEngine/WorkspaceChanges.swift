import Darwin
import Foundation
import MinionsCore

// ST-002: reviewed apply. A sandbox task works on a copy of the workspace; this file holds that
// copy's record (`WorkspaceCopy`), what the user reviews (`ChangeReview`) and the only code that
// writes to the user's folder (`WorkspaceApplier`). Nothing here is reachable from a tool: the
// model cannot apply anything. Behaviour follows Minions' `changes.rs`; the code is ours.
//
// Rules: only files the user named are applied; a file that changed on disk since the copy was
// taken is a conflict and is left exactly as the user has it; a deletion goes to the Trash; no
// symlink is followed and nothing outside the workspace root is touched.

/// One changed file. `before` nil: the task added it. `after` nil: the task deleted it.
public struct ChangeFile: Codable, Sendable, Equatable {
    public var path: String
    public var before: String?
    public var after: String?
    public var applied: Bool

    public init(path: String, before: String?, after: String?, applied: Bool = false) {
        self.path = path
        self.before = before
        self.after = after
        self.applied = applied
    }
}

/// What the user reviews. `revision` names exactly this state: an apply must quote it.
public struct ChangeReview: Codable, Sendable, Equatable {
    public var revision: UUID
    public var files: [ChangeFile]
    public var warnings: [String]

    public init(revision: UUID, files: [ChangeFile], warnings: [String] = []) {
        self.revision = revision
        self.files = files
        self.warnings = warnings
    }
}

public enum WorkspaceChangeError: Error, Equatable, LocalizedError {
    /// The copy changed since the review was shown.
    case staleReview
    case badSelection(String)
    /// The path has no change waiting to be applied.
    case noChange(String)
    /// The file on disk is not what the copy started from (or, for a new file, something is
    /// already there). The user's file is left as it is.
    case conflict(String)
    case workspaceReplaced
    case workspaceUnavailable
    case failed(path: String, reason: String)
    case overLimits(String)
    /// The task is queued or running: its changes are not settled yet.
    case taskNotStopped(TaskState)
    /// The task has no workspace copy (it has no workspace folder, or never used its sandbox).
    case nothingToReview

    public var errorDescription: String? {
        switch self {
        case .staleReview: "The review is out of date. Load the changes again."
        case .badSelection(let why): "Choose the files to apply: \(why)."
        case .noChange(let path): "\(path) has no change waiting to be applied."
        case .conflict(let path):
            "Conflict: \(path) changed in the workspace folder since the task copied it (or is no longer a plain file). It was left as it is."
        case .workspaceReplaced: "The workspace folder was replaced since the task copied it."
        case .workspaceUnavailable: "The workspace folder is not available."
        case .failed(let path, let reason): "Could not apply \(path): \(reason)."
        case .overLimits(let why): "The task's copy is over its limits: \(why)."
        case .taskNotStopped(let state):
            "The task is \(state.rawValue): wait for it to stop before reviewing or applying its changes."
        case .nothingToReview:
            "This task has no file changes to review: it did not use a sandbox on a workspace folder."
        }
    }
}

/// A task's copy of its workspace: what was copied in (`baseline`), what the task left (`files`)
/// and which changes the user has applied. Text only, bounded like `WorkspaceSnapshot`.
public struct WorkspaceCopy: Codable, Sendable, Equatable {
    public static let maxWarnings = 100

    public var taskID: UUID
    /// Real path of the workspace folder when the copy was taken.
    public var root: String
    /// The folder's identity then: an apply refuses a folder that was replaced.
    public var rootDevice: UInt64
    public var rootInode: UInt64
    public var baseline: [String: String]
    public var files: [String: String]
    /// Changes whenever `files` changes.
    public var revision: UUID
    /// Counts and reasons only, never content.
    public var warnings: [String]
    public var applied: Set<String>

    public init(
        taskID: UUID,
        root: String,
        rootDevice: UInt64,
        rootInode: UInt64,
        baseline: [String: String],
        files: [String: String]? = nil,
        revision: UUID = UUID(),
        warnings: [String] = [],
        applied: Set<String> = []
    ) {
        self.taskID = taskID
        self.root = root
        self.rootDevice = rootDevice
        self.rootInode = rootInode
        self.baseline = baseline
        self.files = files ?? baseline
        self.revision = revision
        self.warnings = Array(warnings.prefix(Self.maxWarnings))
        self.applied = applied
    }

    /// Takes the copy of `workspace` for a task: the bounded text snapshot plus the folder's
    /// identity. Nil when the folder is not there.
    public static func capture(taskID: UUID, workspace: URL) -> WorkspaceCopy? {
        WorkspaceSnapshot.read(workspace).map { WorkspaceCopy(taskID: taskID, snapshot: $0) }
    }

    /// The copy made of a snapshot just read: its allowed files are the baseline.
    public init(taskID: UUID, snapshot: WorkspaceSnapshot) {
        var warnings: [String] = []
        if snapshot.skipped > 0 {
            warnings.append("\(snapshot.skipped) file(s) were not copied (too large, not text, or a link).")
        }
        if snapshot.truncated {
            warnings.append(
                "The copy stopped at its limit (\(WorkspaceSnapshot.maxFiles) files, \(WorkspaceSnapshot.maxTotalBytes / (1024 * 1024)) MiB): the rest of the folder is not in it."
            )
        }
        var baseline: [String: String] = [:]
        for file in snapshot.files where Self.isAllowed(file.path.description) {
            baseline[file.path.description] = String(decoding: file.contents, as: UTF8.self)
        }
        self.init(
            taskID: taskID,
            root: snapshot.root,
            rootDevice: snapshot.rootDevice,
            rootInode: snapshot.rootInode,
            baseline: baseline,
            warnings: warnings
        )
    }

    /// Whether a path may be part of a copy and so of a change. The filter on the way out of the
    /// sandbox: relative, at most 12 plain components, nothing hidden, no dependency or build
    /// folder, no private key.
    public static func isAllowed(_ path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count <= SandboxPath.maxBytes,
            !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F || $0 == "\\" })
        else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= WorkspaceSnapshot.maxDepth else { return false }
        return parts.allSatisfy { part in
            let lower = part.lowercased()
            return !lower.isEmpty && lower != "." && lower != ".."
                && part.utf8.count <= SandboxPath.maxComponentBytes
                && !WorkspaceSandbox.isExcluded(lower) && lower != "__pycache__"
        }
    }

    /// The changes, in path order.
    public var review: ChangeReview {
        let paths = Set(baseline.keys).union(files.keys).sorted()
        return ChangeReview(
            revision: revision,
            files: paths.filter { baseline[$0] != files[$0] }.map {
                ChangeFile(path: $0, before: baseline[$0], after: files[$0], applied: applied.contains($0))
            },
            warnings: warnings
        )
    }

    static let leftOutNote =
        "file(s) in the sandbox are not part of the changes (hidden, build, too large or not text)."
    static let heldNote =
        "file(s) could not be read back from the sandbox (too large, not text or unreadable): they are shown as they were before."
    public static let overflowNote =
        "The task left more than a copy can hold (\(WorkspaceSnapshot.maxFiles) files, \(WorkspaceSnapshot.maxTotalBytes / (1024 * 1024)) MiB): its latest changes are not shown."

    /// Replaces `files` with what the task left in its sandbox. Untrusted: paths that are not
    /// allowed and new files over the per-file limit are left out and counted in a warning. A file
    /// the copy already holds that is still in the sandbox but cannot be taken (too large, not
    /// text, unreadable, or the listing was cut) keeps the text it had: a file is shown as deleted
    /// only when the sandbox says it is gone. When the whole does not fit the limits nothing is
    /// taken, and a warning says so. A new revision only when something changed.
    public mutating func harvest(_ harvest: SandboxHarvest) {
        var kept: [String: String] = [:]
        var leftOut = harvest.notAllowed
        var held = 0
        func hold(_ path: String) {
            if let previous = files[path] {
                kept[path] = previous
                held += 1
            } else {
                leftOut += 1
            }
        }
        for path in harvest.files.keys.sorted() {
            guard let text = harvest.files[path], Self.isAllowed(path) else {
                leftOut += 1
                continue
            }
            if text.utf8.count <= WorkspaceSnapshot.maxFileBytes, !text.utf8.contains(0) {
                kept[path] = text
            } else {
                hold(path)
            }
        }
        for path in harvest.unreadable.sorted() where Self.isAllowed(path) && kept[path] == nil { hold(path) }
        if !harvest.complete {
            // The listing was cut: a file not seen may still be there.
            for path in files.keys where kept[path] == nil { hold(path) }
        }
        // A file can't sit where another kept path needs a folder.
        for path in kept.keys.sorted() where kept.keys.contains(where: { path.hasPrefix($0 + "/") }) {
            kept[path] = nil
            leftOut += 1
        }

        warnings.removeAll {
            $0.hasSuffix(Self.leftOutNote) || $0.hasSuffix(Self.heldNote) || $0 == Self.overflowNote
        }
        func warn(_ text: String) { if warnings.count < Self.maxWarnings { warnings.append(text) } }
        let total = kept.values.reduce(0) { $0 + $1.utf8.count }
        guard !harvest.overflow, kept.count <= WorkspaceSnapshot.maxFiles,
            total <= WorkspaceSnapshot.maxTotalBytes
        else {
            warn(Self.overflowNote)
            return
        }
        if leftOut > 0 { warn("\(leftOut) \(Self.leftOutNote)") }
        if held > 0 { warn("\(held) \(Self.heldNote)") }
        guard kept != files else { return }
        // An applied path whose content moved on has a new, unapplied change.
        applied = applied.filter { kept[$0] == files[$0] }
        files = kept
        revision = UUID()
    }

    /// Harvests a complete set of readable files.
    public mutating func harvest(_ sandboxFiles: [String: String]) {
        harvest(SandboxHarvest(files: sandboxFiles))
    }

    /// For a follow-up task: brings the earlier task's changes the user has not applied into this
    /// copy, which was just taken from the folder as it is now. A change is carried only where the
    /// folder still holds what the earlier task started from, so it stays a reviewable change
    /// against the folder; where the user's file moved on, the user's version stays and the change
    /// is not carried. Returns how many were carried and how many were not.
    @discardableResult
    public mutating func carry(from earlier: WorkspaceCopy) -> (carried: Int, notCarried: Int) {
        guard earlier.root == root else { return (0, 0) }
        let before = files
        var carried = 0
        var notCarried = 0
        for change in earlier.review.files where !change.applied {
            let path = change.path
            // Already what the folder holds (applied by hand, or the same edit made there).
            if baseline[path] == change.after { continue }
            let clash = files.keys.contains { $0.hasPrefix(path + "/") || path.hasPrefix($0 + "/") }
            guard baseline[path] == change.before, !(change.after != nil && clash) else {
                notCarried += 1
                continue
            }
            files[path] = change.after
            carried += 1
        }
        let total = files.values.reduce(0) { $0 + $1.utf8.count }
        if files.count > WorkspaceSnapshot.maxFiles || total > WorkspaceSnapshot.maxTotalBytes {
            files = before
            notCarried += carried
            carried = 0
        }
        if notCarried > 0, warnings.count < Self.maxWarnings {
            warnings.append(
                "\(notCarried) change(s) from the earlier task were not carried over: those files changed in the folder since, or no longer fit. They can still be reviewed on the earlier task."
            )
        }
        return (carried, notCarried)
    }
}

/// What was read back out of a task's sandbox. Everything in it is untrusted.
public struct SandboxHarvest: Sendable, Equatable {
    /// Text files by path.
    public var files: [String: String]
    /// Paths that are there but could not be taken as text: too large, not UTF-8, or the read failed.
    public var unreadable: Set<String>
    /// How many paths were skipped unread because a copy never holds them (hidden, build output).
    public var notAllowed: Int
    /// False when the listing was cut short: a path not seen may still exist.
    public var complete: Bool
    /// More allowed files than a copy can hold: none were read.
    public var overflow: Bool

    public init(
        files: [String: String] = [:],
        unreadable: Set<String> = [],
        notAllowed: Int = 0,
        complete: Bool = true,
        overflow: Bool = false
    ) {
        self.files = files
        self.unreadable = unreadable
        self.notAllowed = notAllowed
        self.complete = complete
        self.overflow = overflow
    }
}

/// Applies reviewed changes to the workspace folder. Every file call is relative to an open
/// directory descriptor and refuses symlinks, so a link planted in the folder cannot redirect a
/// write; the folder itself must be the one the copy was taken from.
public struct WorkspaceApplier: Sendable {
    /// Moves a user file to the Trash (a deletion is never an unlink).
    public var trash: @Sendable (URL) throws -> Void

    public init(
        trash: @escaping @Sendable (URL) throws -> Void = { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    ) {
        self.trash = trash
    }

    /// Checks a whole selection without changing anything: the review is current, every path has
    /// an unapplied change, and no file conflicts with what is on disk.
    public func preflight(_ copy: WorkspaceCopy, revision: UUID, paths: [String]) throws(WorkspaceChangeError)
    {
        guard copy.revision == revision else { throw .staleReview }
        guard (1...WorkspaceSnapshot.maxFiles).contains(paths.count) else {
            throw .badSelection("between 1 and \(WorkspaceSnapshot.maxFiles) files")
        }
        guard Set(paths).count == paths.count else { throw .badSelection("a file is listed twice") }
        let root = try openRoot(copy)
        for path in paths { try check(copy, path, root: root) }
    }

    /// Applies one change and records it in `copy.applied`. Checks again first, and once more
    /// just before the file is put in place.
    public func applyOne(_ copy: inout WorkspaceCopy, path: String) throws(WorkspaceChangeError) {
        let root = try openRoot(copy)
        if try check(copy, path, root: root) {
            // The folder already holds the result: nothing is written.
            copy.applied.insert(path)
            return
        }
        let parts = path.split(separator: "/").map(String.init)
        let name = parts[parts.count - 1]
        let directory = try openParent(root, parts.dropLast(), create: copy.files[path] != nil, path: path)

        if let text = copy.files[path] {
            let temp = ".minions-\(UUID().uuidString.lowercased())"
            let fd = openat(
                directory.raw,
                temp,
                O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                mode_t(0o600)
            )
            guard fd >= 0 else { throw .failed(path: path, reason: Self.osError()) }
            let file = Descriptor(fd)
            defer { unlinkat(directory.raw, temp, 0) }
            let bytes = Array(text.utf8)
            var written = 0
            while written < bytes.count {
                let count = bytes[written...].withUnsafeBytes { write(file.raw, $0.baseAddress, $0.count) }
                guard count > 0 else { throw .failed(path: path, reason: Self.osError()) }
                written += count
            }
            // A changed file keeps its permissions; a new one gets the usual 0644.
            var mode = mode_t(0o644)
            if copy.baseline[path] != nil {
                var info = stat()
                guard fstatat(directory.raw, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    throw .conflict(path)
                }
                mode = info.st_mode & 0o777
            }
            guard fchmod(file.raw, mode) == 0, fsync(file.raw) == 0 else {
                throw .failed(path: path, reason: Self.osError())
            }
            try check(copy, path, root: root)
            // rename replaces the file we just compared; link refuses if something appeared.
            let done =
                copy.baseline[path] != nil
                ? renameat(directory.raw, temp, directory.raw, name)
                : linkat(directory.raw, temp, directory.raw, name, 0)
            guard done == 0 else {
                if errno == EEXIST { throw .conflict(path) }
                throw .failed(path: path, reason: Self.osError())
            }
        } else {
            // Deletion: to the Trash, and only the very file that was compared.
            var before = stat()
            guard fstatat(directory.raw, name, &before, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw .conflict(path)
            }
            let url = URL(fileURLWithPath: copy.root + "/" + parts.joined(separator: "/"))
            var now = stat()
            guard lstat(url.path, &now) == 0, now.st_ino == before.st_ino, now.st_dev == before.st_dev else {
                throw .conflict(path)
            }
            do { try trash(url) } catch {
                throw .failed(path: path, reason: "it could not be moved to the Trash")
            }
        }
        _ = fsync(directory.raw)
        copy.applied.insert(path)
    }

    // MARK: Checks

    /// Returns true when the folder already holds this change's result (the same text in a plain
    /// file, or the file already gone): there is then nothing to write, only to mark.
    @discardableResult
    private func check(_ copy: WorkspaceCopy, _ path: String, root: Descriptor) throws(WorkspaceChangeError)
        -> Bool
    {
        guard WorkspaceCopy.isAllowed(path), !copy.applied.contains(path),
            copy.baseline[path] != copy.files[path]
        else { throw .noChange(path) }
        let parts = path.split(separator: "/").map(String.init)
        if let before = copy.baseline[path] {
            // Changed or deleted by the task: the user's file must still be the one copied in.
            // Or it already is what the task left (applied from a follow-up, or by hand).
            guard let directory = try? openParent(root, parts.dropLast(), create: false, path: path)
            else { throw .conflict(path) }
            let name = parts[parts.count - 1]
            let onDisk = Self.readRegular(directory, name)
            if onDisk == Data(before.utf8) { return false }
            if let after = copy.files[path] {
                if onDisk == Data(after.utf8) { return true }
            } else {
                var info = stat()
                if fstatat(directory.raw, name, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT {
                    return true
                }
            }
            throw .conflict(path)
        } else {
            // Added by the task: nothing may be there, and no ancestor may be a link or a file.
            var cursor = root
            for (index, part) in parts.enumerated() {
                var info = stat()
                if fstatat(cursor.raw, part, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                    guard errno == ENOENT else { throw .failed(path: path, reason: Self.osError()) }
                    return false
                }
                // The very file, with the very text, is already there.
                if index == parts.count - 1, let after = copy.files[path],
                    Self.readRegular(cursor, part) == Data(after.utf8)
                {
                    return true
                }
                guard index < parts.count - 1, info.st_mode & S_IFMT == S_IFDIR,
                    let next = Self.openDirectory(cursor, part)
                else { throw .conflict(path) }
                cursor = next
            }
            return false
        }
    }

    private func openRoot(_ copy: WorkspaceCopy) throws(WorkspaceChangeError) -> Descriptor {
        let fd = open(copy.root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw .workspaceUnavailable }
        let root = Descriptor(fd)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw .workspaceUnavailable }
        guard UInt64(truncatingIfNeeded: info.st_dev) == copy.rootDevice,
            UInt64(info.st_ino) == copy.rootInode
        else { throw .workspaceReplaced }
        return root
    }

    /// Walks to the file's folder one real directory at a time, making missing ones for an
    /// addition. A symlink or a file where a folder should be is refused.
    private func openParent(
        _ root: Descriptor,
        _ folders: ArraySlice<String>,
        create: Bool,
        path: String
    ) throws(WorkspaceChangeError) -> Descriptor {
        var cursor = root
        for folder in folders {
            if create, mkdirat(cursor.raw, folder, 0o755) != 0, errno != EEXIST {
                throw .failed(path: path, reason: Self.osError())
            }
            guard let next = Self.openDirectory(cursor, folder) else { throw .conflict(path) }
            cursor = next
        }
        return cursor
    }

    private static func openDirectory(_ parent: Descriptor, _ name: String) -> Descriptor? {
        let fd = openat(parent.raw, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        return fd >= 0 ? Descriptor(fd) : nil
    }

    /// A regular, singly linked file's bytes, or nil for anything else or anything too large.
    private static func readRegular(_ directory: Descriptor, _ name: String) -> Data? {
        let fd = openat(directory.raw, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
            info.st_size <= WorkspaceSnapshot.maxFileBytes,
            let data = try? handle.read(upToCount: WorkspaceSnapshot.maxFileBytes + 1),
            data.count <= WorkspaceSnapshot.maxFileBytes
        else { return nil }
        return data
    }

    private static func osError() -> String { String(cString: strerror(errno)) }

    /// An open descriptor, closed when the last copy goes away.
    private final class Descriptor: Sendable {
        let raw: Int32
        init(_ raw: Int32) { self.raw = raw }
        deinit { close(raw) }
    }
}
