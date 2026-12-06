import Foundation
import MinionsEngine
import Testing

@testable import MinionsContainer

/// The framing that moves many files through one `container exec` (p4-gate: a few hundred files
/// took one or two execs each). What comes back is the sandbox's output: untrusted.
struct BatchFilesTests {
    private func path(_ raw: String) throws -> SandboxPath { try SandboxPath(raw) }

    @Test func writeFramesArePathSizeAndBytesInPathOrder() throws {
        let frames = BatchFiles.writeFrames([
            try path("b/x.py"): Data("hi\n".utf8), try path("a.txt"): Data(),
        ])
        #expect(frames == Data("a.txt\u{0}0\u{0}b/x.py\u{0}3\u{0}hi\n".utf8))
    }

    @Test func writesAreSplitIntoChunksUnderTheByteBudget() throws {
        var files: [SandboxPath: Data] = [:]
        for i in 0..<10 { files[try path("f\(i)")] = Data(count: 40) }
        let chunks = BatchFiles.chunks(files, budget: 100)
        #expect(chunks.count == 5 && chunks.allSatisfy { $0.count == 2 })
        #expect(Set(chunks.flatMap(\.keys)) == Set(files.keys))
    }

    @Test func readRequestIsPathsSeparatedByNul() throws {
        #expect(BatchFiles.readRequest([try path("a"), try path("d/b")]) == Data("a\u{0}d/b".utf8))
    }

    @Test func readFramesDecodeEachOutcome() throws {
        let paths = [try path("a"), try path("b"), try path("c"), try path("d")]
        var out = Data("D5\u{0}hello".utf8)
        out += Data("N\u{0}".utf8)
        out += Data("T\u{0}".utf8)
        out += Data("EPermission denied\u{0}".utf8)
        let read = try BatchFiles.decodeRead(out, paths: paths, cap: 10)
        #expect(read[paths[0]] == .success(Data("hello".utf8)))
        #expect(read[paths[1]] == .failure(.fileNotFound("b")))
        #expect(read[paths[2]] == .failure(.fileTooLarge(path: "c", limit: 10)))
        #expect(read[paths[3]] == .failure(.fileOperationFailed("Permission denied")))
    }

    @Test func dataMayHoldNulAndTheTagLetters() throws {
        let body = Data([0, 68, 0, 78, 0])
        let read = try BatchFiles.decodeRead(Data("D5\u{0}".utf8) + body, paths: [try path("x")], cap: 5)
        #expect(read[try path("x")] == .success(body))
    }

    @Test(arguments: [
        "D5\u{0}hell",  // short body
        "D11\u{0}hello world",  // over the cap
        "D-1\u{0}",  // not a size
        "D\u{0}",  // no size
        "D5\u{0}helloN\u{0}",  // a record more than asked for
        "",  // a record fewer
        "X\u{0}",  // unknown tag
        "N",  // no terminator
        "D99999999999999999999\u{0}",  // size overflow
    ])
    func malformedOutputIsRefusedWhole(_ out: String) throws {
        #expect(throws: SandboxError.self) {
            try BatchFiles.decodeRead(Data(out.utf8), paths: [try self.path("a")], cap: 10)
        }
    }

    @Test func anErrorMessageIsBoundedAndCleaned() throws {
        let long = "E" + String(repeating: "x", count: 5000) + "\u{1B}[31m\u{0}"
        let read = try BatchFiles.decodeRead(Data(long.utf8), paths: [try path("a")], cap: 10)
        guard case .failure(.fileOperationFailed(let message)) = read[try path("a")] else {
            Issue.record("expected a failure")
            return
        }
        #expect(message.count <= 300 && !message.contains("\u{1B}"))
    }

    @Test func readsAreChunkedSoOneExecHoldsBoundedOutput() {
        #expect(BatchFiles.readChunkSize(cap: 256 * 1024) == 63)
        #expect(BatchFiles.readChunkSize(cap: 100 << 20) == 1)
    }
}
