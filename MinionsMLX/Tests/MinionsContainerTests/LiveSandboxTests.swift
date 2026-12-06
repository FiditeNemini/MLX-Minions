import Foundation
import MinionsEngine
import Testing

@testable import MinionsContainer

// ST-001 on the real runtime. Opt-in: boots two container VMs, so it runs only with
// MINIONS_LIVE_SANDBOX=1 (the same checks as `minions-mlx check-sandbox`).

@Test(.enabled(if: ProcessInfo.processInfo.environment["MINIONS_LIVE_SANDBOX"] == "1"))
func liveSandboxGuaranteesHold() async {
    let passed = await SandboxSelfCheck.run(AppleContainerSandbox()) { check in
        #expect(check.passed, "\(check.name): \(check.detail)")
    }
    #expect(passed)
}

// p4-gate: many files through one exec each way, and the per-file fallback when a batch fails.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MINIONS_LIVE_SANDBOX"] == "1"))
func liveBatchFilesRoundTrip() async throws {
    let box = try await AppleContainerSandbox().create(taskID: UUID())
    do {
        var files: [SandboxPath: Data] = [:]
        for i in 0..<300 {
            files[try SandboxPath("pkg\(i % 10)/deep/er/mod\(i).py")] = Data("v = \(i)\n".utf8)
        }
        let binary = Data([0, 68, 0, 78, 0, 255])
        files[try SandboxPath("bin.dat")] = binary
        files[try SandboxPath("big.txt")] = Data(count: 2000)
        let clock = ContinuousClock()
        let start = clock.now
        try await box.writeFiles(files)
        let wrote = clock.now - start
        let missing = try SandboxPath("no/such.txt")
        let read = try await box.readFiles(Array(files.keys) + [missing], maxBytes: 1000)
        let readBack = clock.now - start - wrote
        print("batch: 302 files in \(wrote), out in \(readBack)")
        #expect(wrote < .seconds(10) && readBack < .seconds(10))
        for (path, data) in files where path.description != "big.txt" {
            #expect(read[path] == .success(data), "\(path)")
        }
        #expect(read[try SandboxPath("big.txt")] == .failure(.fileTooLarge(path: "big.txt", limit: 1000)))
        #expect(read[missing] == .failure(.fileNotFound("no/such.txt")))
        // A path that is a folder fails the batch; file by file then names it.
        await #expect(throws: SandboxError.self) {
            try await box.writeFiles([
                try SandboxPath("pkg0"): Data("x".utf8), try SandboxPath("ok.txt"): Data(),
            ])
        }
    } catch {
        try? await box.destroy()
        throw error
    }
    try await box.destroy()
}
