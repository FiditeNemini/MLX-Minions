import Darwin
import Foundation
import MinionsCore
import MinionsEngine
import Synchronization
import Testing

// ST-002 (p4-apply, core): the copy's review and the only code that writes to the user's folder.

private final class Workspace: Sendable {
    let url: URL
    let trashed = Mutex<[String]>([])

    init(_ files: [String: String]) throws {
        let made = FileManager.default.temporaryDirectory
            .appendingPathComponent("minions-apply-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        url = URL(fileURLWithPath: try #require(realpath(made.path, nil).map { String(cString: $0) }))
        for (path, text) in files { try write(path, text) }
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func write(_ path: String, _ text: String) throws {
        let file = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: file)
    }

    func read(_ path: String) -> String? {
        try? String(contentsOf: url.appendingPathComponent(path), encoding: .utf8)
    }

    func copy() throws -> WorkspaceCopy {
        try #require(WorkspaceCopy.capture(taskID: UUID(), workspace: url))
    }

    /// Deletions land in a list instead of the real Trash.
    var applier: WorkspaceApplier {
        WorkspaceApplier { [self] url in
            trashed.withLock { $0.append(url.lastPathComponent) }
            try FileManager.default.removeItem(at: url)
        }
    }
}

@Suite struct WorkspaceCopyTests {
    @Test func theReviewListsAddedChangedAndDeletedFilesOnly() throws {
        let ws = try Workspace(["a.txt": "one\n", "b.txt": "two\n", "keep.txt": "same\n", ".env": "S=1\n"])
        var copy = try ws.copy()
        #expect(copy.baseline.keys.sorted() == ["a.txt", "b.txt", "keep.txt"])
        #expect(copy.review.files.isEmpty)
        let first = copy.revision

        copy.harvest(["a.txt": "ONE\n", "keep.txt": "same\n", "new/c.txt": "three\n"])
        #expect(copy.revision != first)
        #expect(
            copy.review.files == [
                ChangeFile(path: "a.txt", before: "one\n", after: "ONE\n", applied: false),
                ChangeFile(path: "b.txt", before: "two\n", after: nil, applied: false),
                ChangeFile(path: "new/c.txt", before: nil, after: "three\n", applied: false),
            ]
        )
        // The same files again: the review the user saw is still the current one.
        let second = copy.revision
        copy.harvest(["a.txt": "ONE\n", "keep.txt": "same\n", "new/c.txt": "three\n"])
        #expect(copy.revision == second)
    }

    @Test func whatTheSandboxMayNotHandBackIsLeftOutAndCounted() throws {
        let ws = try Workspace(["a.txt": "one\n"])
        var copy = try ws.copy()
        copy.harvest([
            "a.txt": "one\n", ".git/config": "x", "node_modules/m/i.js": "x", "__pycache__/a.pyc": "x",
            "id.pem": "x", "../escape.txt": "x", "/etc/passwd": "x", "a\\b": "x", "nul.txt": "a\u{0}b",
            "big.txt": String(repeating: "a", count: WorkspaceSnapshot.maxFileBytes + 1),
            "a.txt/inside": "x",
        ])
        #expect(copy.review.files.isEmpty)
        #expect(copy.warnings.count == 1 && copy.warnings[0].hasPrefix("10 file(s) in the sandbox"))
        for path in ["a/b.txt", "Makefile", "src/deep/x.py"] { #expect(WorkspaceCopy.isAllowed(path)) }
        for path in ["", ".", "..", "a//b", "a/", "/a", ".hidden", "a/.b", "x/Node_Modules/y", "k.KEY"] {
            #expect(!WorkspaceCopy.isAllowed(path), "\(path)")
        }
        #expect(!WorkspaceCopy.isAllowed(Array(repeating: "d", count: 13).joined(separator: "/")))
    }
}

@Suite struct WorkspaceApplierTests {
    @Test func appliesOnlyTheNamedFilesAndKeepsPermissions() throws {
        let ws = try Workspace(["run.sh": "echo old\n", "gone.txt": "bye\n", "other.txt": "o\n"])
        chmod(ws.url.appendingPathComponent("run.sh").path, 0o750)
        var copy = try ws.copy()
        copy.harvest(["run.sh": "echo new\n", "other.txt": "changed\n", "docs/new/note.md": "hi\n"])
        let applier = ws.applier
        let chosen = ["run.sh", "gone.txt", "docs/new/note.md"]
        try applier.preflight(copy, revision: copy.revision, paths: chosen)
        for path in chosen { try applier.applyOne(&copy, path: path) }

        #expect(ws.read("run.sh") == "echo new\n" && ws.read("docs/new/note.md") == "hi\n")
        var info = stat()
        stat(ws.url.appendingPathComponent("run.sh").path, &info)
        #expect(info.st_mode & 0o777 == 0o750)
        #expect(ws.read("gone.txt") == nil && ws.trashed.withLock { $0 } == ["gone.txt"])
        // Not named, so not applied.
        #expect(ws.read("other.txt") == "o\n")
        #expect(copy.applied == Set(chosen))
        #expect(copy.review.files.map(\.applied) == [true, true, false, true])
        // No temporary file is left behind.
        let names = try FileManager.default.contentsOfDirectory(atPath: ws.url.path)
        #expect(names.allSatisfy { !$0.hasPrefix(".minions-") })
        // Applied once.
        #expect(throws: WorkspaceChangeError.noChange("run.sh")) {
            try applier.applyOne(&copy, path: "run.sh")
        }
    }

    @Test func aFileTheUserChangedIsAConflictAndIsLeftAlone() throws {
        let ws = try Workspace(["a.txt": "one\n", "b.txt": "two\n", "c.txt": "three\n"])
        var copy = try ws.copy()
        copy.harvest(["a.txt": "agent\n", "c.txt": "three\n", "d.txt": "agent\n"])  // b deleted, d added
        try ws.write("a.txt", "user edit\n")
        try ws.write("b.txt", "user edit\n")
        try ws.write("d.txt", "user file\n")
        let applier = ws.applier
        for path in ["a.txt", "b.txt", "d.txt"] {
            #expect(throws: WorkspaceChangeError.conflict(path)) {
                try applier.preflight(copy, revision: copy.revision, paths: [path])
            }
            #expect(throws: WorkspaceChangeError.conflict(path)) { try applier.applyOne(&copy, path: path) }
        }
        #expect(ws.read("a.txt") == "user edit\n" && ws.read("b.txt") == "user edit\n")
        #expect(ws.read("d.txt") == "user file\n")
        #expect(copy.applied.isEmpty && ws.trashed.withLock { $0 }.isEmpty)
        // A file the user deleted is a conflict too, not a silent re-creation.
        try FileManager.default.removeItem(at: ws.url.appendingPathComponent("a.txt"))
        #expect(throws: WorkspaceChangeError.conflict("a.txt")) { try applier.applyOne(&copy, path: "a.txt") }
        #expect(ws.read("a.txt") == nil)
    }

    @Test func refusesStaleReviewsBadSelectionsAndPathsWithoutAChange() throws {
        let ws = try Workspace(["a.txt": "one\n", "same.txt": "s\n"])
        var copy = try ws.copy()
        copy.harvest(["a.txt": "two\n", "same.txt": "s\n"])
        let applier = ws.applier
        #expect(throws: WorkspaceChangeError.staleReview) {
            try applier.preflight(copy, revision: UUID(), paths: ["a.txt"])
        }
        #expect(throws: WorkspaceChangeError.self) {
            try applier.preflight(copy, revision: copy.revision, paths: [])
        }
        #expect(throws: WorkspaceChangeError.self) {
            try applier.preflight(copy, revision: copy.revision, paths: ["a.txt", "a.txt"])
        }
        for path in ["same.txt", "missing.txt", "../a.txt", "/etc/hosts", ".env"] {
            #expect(throws: WorkspaceChangeError.noChange(path)) {
                try applier.preflight(copy, revision: copy.revision, paths: [path])
            }
        }
        #expect(ws.read("a.txt") == "one\n")
    }

    @Test func neverWritesThroughASymlinkOrIntoAReplacedFolder() throws {
        let outside = try Workspace(["target.txt": "outside\n"])
        let ws = try Workspace(["a.txt": "one\n", "dir/b.txt": "two\n"])
        var copy = try ws.copy()
        copy.harvest([
            "a.txt": "agent\n", "dir/b.txt": "agent\n", "link/new.txt": "agent\n", "dir/c.txt": "agent\n",
        ])
        let applier = ws.applier
        let fm = FileManager.default

        // The file became a link to a file outside with the same bytes as the baseline.
        try outside.write("target.txt", "one\n")
        try fm.removeItem(at: ws.url.appendingPathComponent("a.txt"))
        try fm.createSymbolicLink(
            atPath: ws.url.appendingPathComponent("a.txt").path,
            withDestinationPath: outside.url.appendingPathComponent("target.txt").path
        )
        #expect(throws: WorkspaceChangeError.conflict("a.txt")) { try applier.applyOne(&copy, path: "a.txt") }
        #expect(outside.read("target.txt") == "one\n")

        // A folder that is a link out of the workspace: nothing is created behind it.
        try fm.createSymbolicLink(
            atPath: ws.url.appendingPathComponent("link").path,
            withDestinationPath: outside.url.path
        )
        #expect(throws: WorkspaceChangeError.conflict("link/new.txt")) {
            try applier.applyOne(&copy, path: "link/new.txt")
        }
        #expect(outside.read("new.txt") == nil)

        // The folder of an existing file replaced by a link.
        try fm.removeItem(at: ws.url.appendingPathComponent("dir"))
        try outside.write("b.txt", "two\n")
        try fm.createSymbolicLink(
            atPath: ws.url.appendingPathComponent("dir").path,
            withDestinationPath: outside.url.path
        )
        for path in ["dir/b.txt", "dir/c.txt"] {
            #expect(throws: WorkspaceChangeError.conflict(path)) { try applier.applyOne(&copy, path: path) }
        }
        #expect(outside.read("b.txt") == "two\n" && outside.read("c.txt") == nil)

        // A hard-linked file is not "the user's one file" any more.
        let linked = try Workspace(["h.txt": "one\n"])
        var linkedCopy = try linked.copy()
        linkedCopy.harvest(["h.txt": "agent\n"])
        try fm.linkItem(
            at: linked.url.appendingPathComponent("h.txt"),
            to: outside.url.appendingPathComponent("h2.txt")
        )
        #expect(throws: WorkspaceChangeError.conflict("h.txt")) {
            try applier.applyOne(&linkedCopy, path: "h.txt")
        }

        // The whole workspace folder replaced by another with the same content.
        let moved = try Workspace(["a.txt": "one\n"])
        var movedCopy = try moved.copy()
        movedCopy.harvest(["a.txt": "agent\n"])
        try fm.removeItem(at: moved.url)
        try fm.createDirectory(at: moved.url, withIntermediateDirectories: true)
        try moved.write("a.txt", "one\n")
        #expect(throws: WorkspaceChangeError.workspaceReplaced) {
            try applier.applyOne(&movedCopy, path: "a.txt")
        }
        #expect(moved.read("a.txt") == "one\n")
        try fm.removeItem(at: moved.url)
        #expect(throws: WorkspaceChangeError.workspaceUnavailable) {
            try applier.preflight(movedCopy, revision: movedCopy.revision, paths: ["a.txt"])
        }
    }

    @Test func aLaterHarvestKeepsAppliedMarksOnlyForUnchangedFiles() throws {
        let ws = try Workspace(["a.txt": "one\n", "b.txt": "two\n"])
        var copy = try ws.copy()
        copy.harvest(["a.txt": "A\n", "b.txt": "B\n"])
        let applier = ws.applier
        try applier.applyOne(&copy, path: "a.txt")
        try applier.applyOne(&copy, path: "b.txt")
        copy.harvest(["a.txt": "A\n", "b.txt": "B2\n"])
        #expect(copy.applied == ["a.txt"])
    }
}

// D-025 item 4: a change carried into a follow-up is listed on both tasks. Applied from one, the
// folder already holds it when the other is applied: that is "applied", not a conflict.
@Suite struct AlreadyOnDiskTests {
    private func inode(_ ws: Workspace, _ path: String) -> UInt64 {
        var info = stat()
        return stat(ws.url.appendingPathComponent(path).path, &info) == 0 ? UInt64(info.st_ino) : 0
    }

    @Test func aChangeTheFolderAlreadyHoldsIsMarkedAppliedWithoutWriting() throws {
        let ws = try Workspace(["a.txt": "one\n", "gone.txt": "bye\n", "c.txt": "c\n"])
        var copy = try ws.copy()
        copy.harvest(["a.txt": "two\n", "new.txt": "n\n", "c.txt": "C\n"])
        // The same edit, addition and deletion were already made in the folder.
        try ws.write("a.txt", "two\n")
        try ws.write("new.txt", "n\n")
        try FileManager.default.removeItem(at: ws.url.appendingPathComponent("gone.txt"))
        let before = [inode(ws, "a.txt"), inode(ws, "new.txt")]

        let applier = ws.applier
        let paths = ["a.txt", "gone.txt", "new.txt", "c.txt"]
        try applier.preflight(copy, revision: copy.revision, paths: paths)
        for path in paths { try applier.applyOne(&copy, path: path) }
        #expect(copy.applied == Set(paths))
        // Nothing was rewritten or trashed for the three already there; c.txt was applied.
        #expect([inode(ws, "a.txt"), inode(ws, "new.txt")] == before)
        #expect(ws.trashed.withLock { $0 }.isEmpty)
        #expect(ws.read("c.txt") == "C\n" && ws.read("a.txt") == "two\n" && ws.read("gone.txt") == nil)
    }

    @Test func anythingElseInTheFolderIsStillAConflict() throws {
        let ws = try Workspace(["a.txt": "one\n", "gone.txt": "bye\n"])
        var copy = try ws.copy()
        copy.harvest(["a.txt": "two\n", "add.txt": "mine\n"])
        try ws.write("a.txt", "the user's\n")
        try ws.write("add.txt", "theirs\n")
        try ws.write("gone.txt", "kept and edited\n")
        let applier = ws.applier
        for path in ["a.txt", "add.txt", "gone.txt"] {
            #expect(throws: WorkspaceChangeError.conflict(path)) { try applier.applyOne(&copy, path: path) }
        }
        #expect(copy.applied.isEmpty)
        #expect(ws.read("a.txt") == "the user's\n" && ws.read("add.txt") == "theirs\n")
        #expect(ws.read("gone.txt") == "kept and edited\n")

        // A link whose target happens to hold the new text is not "already there".
        try FileManager.default.removeItem(at: ws.url.appendingPathComponent("a.txt"))
        try ws.write("elsewhere.txt", "two\n")
        try FileManager.default.createSymbolicLink(
            atPath: ws.url.appendingPathComponent("a.txt").path,
            withDestinationPath: ws.url.appendingPathComponent("elsewhere.txt").path
        )
        #expect(throws: WorkspaceChangeError.conflict("a.txt")) { try applier.applyOne(&copy, path: "a.txt") }
    }
}
