import Darwin
import Foundation
import MinionsCore

// ST-001 / ST-002: the bounded, text-only copy of a task's workspace folder that seeds its
// sandbox. Read once on the host, never written: the sandbox gets bytes, not a mount. The limits
// and what is left out are Minions' (`changes.rs`): at most 500 files and 2 MiB in all, 256 KiB
// per file, UTF-8 text only, no hidden, dependency or build paths, no private keys, and no
// symlink is ever followed.

public struct WorkspaceSnapshot: Sendable, Equatable {
    public static let maxFiles = 500
    public static let maxFileBytes = 256 * 1024
    public static let maxTotalBytes = 2 * 1024 * 1024
    public static let maxDepth = 12

    public struct File: Sendable, Equatable {
        public var path: SandboxPath
        public var contents: Data
    }

    /// Real path of the folder that was read, and its identity then (device and inode): reviewed
    /// apply refuses a folder that was replaced since.
    public var root = ""
    public var rootDevice: UInt64 = 0
    public var rootInode: UInt64 = 0
    /// In path order.
    public var files: [File] = []
    /// Files left out one by one: too large, not UTF-8 text, a link or special file, unreadable,
    /// or with a name the sandbox does not accept.
    public var skipped = 0
    /// The copy stopped at the file-count, total-size or depth limit: there was more.
    public var truncated = false

    public var totalBytes: Int { files.reduce(0) { $0 + $1.contents.count } }

    /// Reads the folder, or nil when it is not there or not a folder.
    public static func read(_ workspace: URL) -> WorkspaceSnapshot? {
        guard let root = WorkspaceSandbox.realpath(workspace.path) else { return nil }
        var info = stat()
        guard stat(root, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        var snapshot = WorkspaceSnapshot()
        snapshot.root = root
        snapshot.rootDevice = UInt64(truncatingIfNeeded: info.st_dev)
        snapshot.rootInode = UInt64(info.st_ino)
        var total = 0
        snapshot.walk(root, relative: [], total: &total)
        return snapshot
    }

    /// Returns false once a limit stopped the copy.
    @discardableResult
    private mutating func walk(_ directory: String, relative: [String], total: inout Int) -> Bool {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
            skipped += 1
            return true
        }
        for name in names.sorted() where !WorkspaceSandbox.isExcluded(name) {
            let path = directory + "/" + name
            var info = stat()
            // lstat: a symlink is counted as skipped, never followed out of the folder.
            guard lstat(path, &info) == 0 else {
                skipped += 1
                continue
            }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                guard relative.count + 1 < Self.maxDepth else {
                    truncated = true
                    continue
                }
                if !walk(path, relative: relative + [name], total: &total) { return false }
            case S_IFREG:
                guard files.count < Self.maxFiles else {
                    truncated = true
                    return false
                }
                guard info.st_size <= Self.maxFileBytes,
                    let sandboxPath = try? SandboxPath((relative + [name]).joined(separator: "/")),
                    case .success(let opened) = WorkspaceSandbox.openRegular(path),
                    let data = WorkspaceSandbox.read(opened.handle, offset: 0, count: Self.maxFileBytes + 1),
                    data.count <= Self.maxFileBytes, !data.contains(0),
                    String(data: data, encoding: .utf8) != nil
                else {
                    skipped += 1
                    continue
                }
                guard total + data.count <= Self.maxTotalBytes else {
                    truncated = true
                    return false
                }
                total += data.count
                files.append(File(path: sandboxPath, contents: data))
            default:
                skipped += 1
            }
        }
        return true
    }
}
