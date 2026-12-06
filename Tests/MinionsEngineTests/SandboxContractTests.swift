import Foundation
import MinionsCore
import MinionsStore
import Testing

@testable import MinionsEngine

// ST-001: the sandbox contract, through the in-memory StubSandboxRuntime.

@Suite struct SandboxPathTests {
    @Test func relativePathsNormalise() throws {
        #expect(try SandboxPath("src/main.swift").components == ["src", "main.swift"])
        #expect(try SandboxPath("./src//a/./b/").description == "src/a/b")
        #expect(try SandboxPath("").isRoot)
        #expect(try SandboxPath(".").isRoot)
        #expect(try SandboxPath("a/b").absolute(under: "/tmp/workspace") == "/tmp/workspace/a/b")
        #expect(SandboxPath.root.absolute(under: "/tmp/workspace") == "/tmp/workspace")
        #expect(try SandboxPath("a/b/c").parent == SandboxPath("a/b"))
    }

    @Test(arguments: [
        "/etc/passwd", "/Users/someone/secret", "~/notes", "~root", "../x", "a/../../b", "a/..",
        "a\u{0}b", "a\nb", "a\\b", String(repeating: "a", count: 256),
        String(repeating: "a/", count: 65), String(repeating: "x", count: 1025),
    ])
    func hostPathsAndEscapesAreRefused(_ raw: String) {
        #expect(throws: SandboxError.self) { try SandboxPath(raw) }
    }
}

@Suite struct SandboxCommandTests {
    let limits = SandboxLimits(defaultTimeout: .seconds(10), maxTimeout: .seconds(60), outputCap: 100)

    @Test func defaultsAndCapsResolve() throws {
        let r = try SandboxCommand(argv: ["ls"]).resolved(under: limits)
        #expect(r.timeout == .seconds(10) && r.outputCap == 100)
        let s = try SandboxCommand(argv: ["ls"], timeout: .seconds(5), outputCap: 1000).resolved(
            under: limits
        )
        #expect(s.timeout == .seconds(5) && s.outputCap == 100)
    }

    @Test(arguments: [
        SandboxCommand(argv: []),
        SandboxCommand(argv: [""]),
        SandboxCommand(argv: ["--help"]),
        SandboxCommand(argv: ["echo", "a\u{0}b"]),
        SandboxCommand(argv: ["sleep", "1"], timeout: .seconds(61)),
        SandboxCommand(argv: ["sleep", "1"], timeout: .zero),
        SandboxCommand(argv: ["echo"], outputCap: 0),
        SandboxCommand(argv: Array(repeating: "x", count: SandboxCommand.maxArguments + 1)),
    ])
    func badCommandsAreRefused(_ command: SandboxCommand) {
        #expect(throws: SandboxError.self) { try command.resolved(under: limits) }
    }

    @Test func badLimitsAreRefused() {
        #expect(throws: SandboxError.self) { try SandboxLimits(cpus: 0).validate() }
        #expect(throws: SandboxError.self) {
            try SandboxLimits(defaultTimeout: .seconds(10), maxTimeout: .seconds(5)).validate()
        }
    }

    @Test func outputIsCutAtTheCapWithoutSplittingACharacter() {
        #expect(SandboxOutput.text(Data("hello".utf8), cap: 10) == ("hello", false))
        #expect(SandboxOutput.text(Data("hello".utf8), cap: 3) == ("hel", true))
        #expect(SandboxOutput.text(Data("aé".utf8), cap: 2) == ("a", true))  // é is 2 bytes
        #expect(SandboxOutput.text(Data("abc".utf8), cap: 3, totalBytes: 9) == ("abc", true))
        #expect(SandboxOutput.message(Data("Error:\u{1B}[31m bad\nthing".utf8)) == "Error: [31m bad thing")
        #expect(SandboxOutput.message(Data(String(repeating: "x", count: 900).utf8), limit: 10).count == 11)
    }
}

@Suite struct StubSandboxTests {
    let task = UUID()

    @Test func lifecycleCreateRunDestroy() async throws {
        let runtime = StubSandboxRuntime()
        #expect(await runtime.availability().isAvailable)
        let box = try await runtime.create(taskID: task)
        #expect(box.taskID == task)
        await #expect(throws: SandboxError.alreadyExists(task)) { try await runtime.create(taskID: task) }
        let result = try await box.run(SandboxCommand(argv: ["echo", "hi"]))
        #expect(result.succeeded && result.stdout == "(stub) echo hi\n")
        try await box.destroy()
        try await box.destroy()  // idempotent
        await #expect(throws: SandboxError.noSandbox(task)) {
            try await box.run(SandboxCommand(argv: ["true"]))
        }
        #expect(await runtime.liveTaskIDs.isEmpty)
    }

    @Test func aCommandPastItsTimeoutIsStoppedWithoutAnExitCode() async throws {
        let runtime = StubSandboxRuntime { command in
            command.argv == ["sleep", "100"]
                ? StubCommandOutcome(duration: .seconds(100)) : StubCommandOutcome()
        }
        let box = try await runtime.create(taskID: task)
        let slow = try await box.run(SandboxCommand(argv: ["sleep", "100"], timeout: .seconds(2)))
        #expect(slow.timedOut && slow.exitCode == nil && !slow.succeeded && slow.duration == .seconds(2))
        #expect(try await box.run(SandboxCommand(argv: ["true"])).succeeded)  // still usable
    }

    @Test func outputOverTheCapIsCutAndFlagged() async throws {
        let runtime = StubSandboxRuntime(limits: SandboxLimits(outputCap: 8)) { _ in
            StubCommandOutcome(exitCode: 3, stdout: String(repeating: "o", count: 20), stderr: "short")
        }
        let box = try await runtime.create(taskID: task)
        let r = try await box.run(SandboxCommand(argv: ["spam"]))
        #expect(r.exitCode == 3 && r.stdout == "oooooooo" && r.stdoutTruncated)
        #expect(r.stderr == "short" && !r.stderrTruncated)
        let smaller = try await box.run(SandboxCommand(argv: ["spam"], outputCap: 2))
        #expect(smaller.stdout == "oo" && smaller.stderr == "sh" && smaller.stderrTruncated)
    }

    @Test func filesRoundTripWithinTheirCaps() async throws {
        let runtime = StubSandboxRuntime(limits: SandboxLimits(fileReadCap: 10, fileWriteCap: 16, listCap: 2))
        let box = try await runtime.create(taskID: task)
        let bytes = Data([0, 1, 2, 255, 10])
        try await box.writeFile(SandboxPath("src/a.bin"), contents: bytes)
        #expect(try await box.readFile(SandboxPath("./src/a.bin"), maxBytes: nil) == bytes)
        await #expect(throws: SandboxError.fileTooLarge(path: "src/a.bin", limit: 4)) {
            try await box.readFile(SandboxPath("src/a.bin"), maxBytes: 4)
        }
        await #expect(throws: SandboxError.fileTooLarge(path: "big", limit: 16)) {
            try await box.writeFile(SandboxPath("big"), contents: Data(count: 17))
        }
        try await box.writeFile(SandboxPath("medium"), contents: Data(count: 12))
        await #expect(throws: SandboxError.fileTooLarge(path: "medium", limit: 10)) {
            try await box.readFile(SandboxPath("medium"), maxBytes: 100)  // capped by fileReadCap
        }
        await #expect(throws: SandboxError.fileNotFound("nope")) {
            try await box.readFile(SandboxPath("nope"), maxBytes: nil)
        }
        await #expect(throws: SandboxError.self) { try await box.writeFile(.root, contents: Data()) }
        await #expect(throws: SandboxError.self) {
            try await box.writeFile(SandboxPath("src"), contents: Data())
        }
        await #expect(throws: SandboxError.self) {
            try await box.writeFile(SandboxPath("src/a.bin/x"), contents: Data())
        }
        try await box.writeFile(SandboxPath("c"), contents: Data())
        let listing = try await box.listFiles()
        #expect(listing.files.map(\.description) == ["c", "medium"] && listing.truncated)
    }

    @Test func anUnavailableRuntimeFailsClearlyAndNeverRunsAnything() async throws {
        let runtime = StubSandboxRuntime(unavailableReason: "container service is not running") { _ in
            Issue.record("a command ran although the runtime is unavailable")
            return StubCommandOutcome()
        }
        #expect(await runtime.availability() == .unavailable(reason: "container service is not running"))
        await #expect(throws: MinionsError.sandboxUnavailable("container service is not running")) {
            try await runtime.create(taskID: task)
        }
        await #expect(throws: MinionsError.self) { try await runtime.removeLeftovers(keeping: []) }
    }

    @Test func leftoversAreRemovedButActiveTasksKept() async throws {
        let old = UUID()
        let runtime = StubSandboxRuntime(leftovers: [old])
        await #expect(throws: SandboxError.alreadyExists(old)) { try await runtime.create(taskID: old) }
        let active = try await runtime.create(taskID: task)
        let removed = try await runtime.removeLeftovers(keeping: [task])
        #expect(removed == ["stub-task-\(old.uuidString.lowercased())"])
        #expect(await runtime.liveTaskIDs == [task])
        #expect(try await active.run(SandboxCommand(argv: ["true"])).succeeded)
    }

    @Test func launchRecoveryRemovesLeftoverSandboxes() async throws {
        let old = UUID()
        let engine = MinionsEngine(
            backend: StubBackend(sandboxes: StubSandboxRuntime(leftovers: [old])),
            stores: try MinionsStores.inMemory()
        )
        let report = try await engine.recoverAtLaunch()
        #expect(report.sandboxesRemoved.count == 1 && report.sandboxSweepSkipped == nil)

        let offline = MinionsEngine(
            backend: StubBackend(sandboxes: StubSandboxRuntime(unavailableReason: "not installed")),
            stores: try MinionsStores.inMemory()
        )
        let skipped = try await offline.recoverAtLaunch()  // never fails recovery
        #expect(skipped.sandboxesRemoved.isEmpty && skipped.sandboxSweepSkipped == "not installed")
    }
}
