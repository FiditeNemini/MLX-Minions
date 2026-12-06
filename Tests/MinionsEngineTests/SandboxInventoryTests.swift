import Foundation
import MinionsCore
import Testing

@testable import MinionsEngine

// Toolsets ▸ Sandbox (UAT 24 Nov): what the sandbox image holds, read by one fixed, read-only
// script in a throwaway sandbox made exactly like a task's (offline, no mounts).
@Suite struct SandboxInventoryTests {
    static let sample = """
        @os Alpine Linux v3.24
        @pkg busybox 1.37.0-r31
        @pkg python3 3.14.10-r1
        @pkg npm 11.12.1-r0
        @prog python3 Python 3.14.10
        @prog node v24.22.3
        @prog npm 12.2.2
        @prog git git version 2.54.1
        some stray line
        """

    @Test func theOutputIsReadLineByLine() {
        let inventory = SandboxInventory.parse(Self.sample)
        #expect(inventory.system == "Alpine Linux v3.24")
        #expect(inventory.packages.map(\.name) == ["busybox", "npm", "python3"])
        #expect(inventory.packages.first { $0.name == "npm" }?.version == "11.12.1-r0")
        #expect(inventory.programs.map(\.name) == ["git", "node", "npm", "python3"])
        #expect(inventory.programs.first { $0.name == "git" }?.version == "2.54.1")
        #expect(inventory.programs.first { $0.name == "python3" }?.version == "3.14.10")
        #expect(inventory.programs.first { $0.name == "node" }?.version == "24.22.3")
    }

    @Test func itIsBoundedAndCleaned() {
        let flood =
            (0..<5000).map { "@pkg p\($0) 1.0" }.joined(separator: "\n")
            + "\n@pkg evil\u{1B}[31m 1.0\n@os " + String(repeating: "x", count: 500)
        let inventory = SandboxInventory.parse(flood)
        #expect(inventory.packages.count == SandboxInventory.maxPackages)
        #expect(inventory.packages.allSatisfy { !$0.name.contains("\u{1B}") })
        #expect((inventory.system ?? "").count <= SandboxInventory.maxField)
    }

    @Test func takingItUsesAThrowawaySandboxAndRemovesIt() async throws {
        let ran = StubRecorder()
        let runtime = StubSandboxRuntime { command in
            ran.record(command.argv)
            return StubCommandOutcome(stdout: Self.sample)
        }
        let inventory = try await SandboxInventory.take(runtime: runtime)
        #expect(inventory.programs.count == 4)
        #expect(ran.argvs == [["/bin/sh", "-c", SandboxInventory.script]])
        #expect(try await runtime.removeLeftovers(keeping: []).isEmpty)
    }

    @Test func aFailedScriptSaysWhy() async {
        let runtime = StubSandboxRuntime { _ in StubCommandOutcome(exitCode: 1, stderr: "sh: not found") }
        await #expect(throws: SandboxInventory.Problem.self) {
            _ = try await SandboxInventory.take(runtime: runtime)
        }
    }
}

private final class StubRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _argvs: [[String]] = []
    var argvs: [[String]] { lock.withLock { _argvs } }
    func record(_ argv: [String]) { lock.withLock { _argvs.append(argv) } }
}
